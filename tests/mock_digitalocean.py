#!/usr/bin/env python3
"""Stateful mock of the DigitalOcean API and Spaces, for
scripts/smoke_digitalocean.sh.

Usage: mock_digitalocean.py PORT TOKEN SPACES_ACCESS_KEY SPACES_SECRET_KEY

One port serves both:
  /v2/...       the DigitalOcean API (Bearer TOKEN required, 401 otherwise):
                droplets (+ actions), vpcs, firewalls, tags (+ resources),
                projects (+ resources), reserved IPs (+ actions), account SSH
                keys, Spaces keys, actions. Lists are paginated
                (links.pages.next) with at most `page_size` items per page.
  /<bucket>     Spaces, path style: PUT/DELETE bucket and GET/PUT ?versioning,
                ?acl, ?lifecycle (PUT needs a correct Content-MD5). Every request
                must carry a valid SigV4 signature for the Spaces key pair.

Control (no auth):
  POST /_ctl   {"fail_status": N, "fail_count": K, "fail_methods": ["GET"],
                "fail_prefix": "/v2/", "rate_limit": K, "retry_after": S,
                "page_size": N}
               fail_*: answer N for the next K matching requests (K = -1: until
               reset; fail_status 0 resets). rate_limit: answer 429 with
               Retry-After: S to the next K API requests.
  POST /_oob   {"kind": "firewall"|"droplet"|"vpc"|"project"|"key"|"bucket"|"ssh_key",
                "id": ..., "set": {...}}   change an object behind dam's back
                ("key" is a Spaces key, "ssh_key" an account SSH key by id)
               {"kind": "project_resources", "id": ..., "remove": "urn"}
  GET  /_state everything held, as JSON
  GET  /_log   requests seen ("METHOD /path?query"); POST /_log clears it
"""
import base64
import hashlib
import hmac
import http.server
import json
import re
import sys
import threading
import urllib.parse
import uuid

PORT = int(sys.argv[1])
TOKEN = sys.argv[2]
SPACES_AK = sys.argv[3]
SPACES_SK = sys.argv[4]

lock = threading.Lock()
ctl = {"fail_status": 0, "fail_count": 0, "fail_methods": [], "fail_prefix": "/v2/",
       "rate_limit": 0, "retry_after": 1, "page_size": 2}
log = []
seq = {"droplet": 100, "action": 5000, "ip": 10, "key": 900}

droplets = {}      # id(str) -> droplet dict (+ "_user_data", "_gets")
vpcs = {}
firewalls = {}
tags = {}          # name -> {"name": name}
projects = {}
project_res = {}   # project id -> [urn]
reserved_ips = {}  # ip -> {"ip", "region", "droplet_id"}
actions = {}       # id -> action dict (+ "_gets")
spaces_keys = {}   # access key -> key dict (+ "_secret")
buckets = {}       # name -> {"region", "acl", "versioning", "lifecycle", "objects"}

DEFAULT_PROJECT = "proj-default"
projects[DEFAULT_PROJECT] = {"id": DEFAULT_PROJECT, "name": "default", "description": "",
                             "purpose": "Just trying out DigitalOcean", "environment": "",
                             "is_default": True}
project_res[DEFAULT_PROJECT] = []

ssh_keys = []
for i, name in enumerate(["alice", "bob", "ci", "deploy", "admin"]):
    ssh_keys.append({"id": 4000 + i, "name": name,
                     "fingerprint": "aa:bb:cc:dd:%02x" % i,
                     "public_key": "ssh-ed25519 AAAAC3Nza%s %s" % (name, name)})


def now():
    return "2026-12-08T00:00:00Z"


def new_action(kind, resource_id, rtype="droplet"):
    seq["action"] += 1
    a = {"id": seq["action"], "status": "in-progress", "type": kind,
         "resource_id": resource_id, "resource_type": rtype, "_gets": 0}
    actions[str(a["id"])] = a
    return a


def public(obj):
    return {k: v for k, v in obj.items() if not k.startswith("_")}


def droplet_view(d):
    d = dict(d)
    d["_gets"] = d.get("_gets", 0)
    return public(d)


def urn_exists(urn):
    parts = urn.split(":", 2)
    if len(parts) != 3:
        return False
    _, typ, ident = parts
    if typ == "droplet":
        return ident in droplets
    if typ == "floatingip":
        return ident in reserved_ips
    if typ == "space":
        return ident in buckets
    if typ == "vpc":
        return ident in vpcs
    return True


def unassign_urn(urn):
    for pid in project_res:
        if urn in project_res[pid]:
            project_res[pid].remove(urn)


def norm_rules(rules, side):
    out = []
    for r in rules or []:
        r = json.loads(json.dumps(r))
        p = r.get("protocol")
        if p == "icmp":
            r["ports"] = "0"
        elif r.get("ports") in ("all", "", None):
            r["ports"] = "0"
        r.setdefault(side, {})
        out.append(r)
    return out


# ---- SigV4 verification (an independent implementation) ----

def sigv4_ok(method, path, query, headers, body):
    auth = headers.get("authorization", "")
    m = re.match(r"AWS4-HMAC-SHA256 Credential=([^/]+)/(\d{8})/([^/]+)/s3/aws4_request, "
                 r"SignedHeaders=([^,]+), Signature=([0-9a-f]{64})$", auth)
    if not m:
        return False, "malformed Authorization"
    ak, date, region, signed, sig = m.groups()
    if ak != SPACES_AK:
        return False, "unknown access key"
    payload_hash = hashlib.sha256(body).hexdigest()
    if headers.get("x-amz-content-sha256") != payload_hash:
        return False, "x-amz-content-sha256 does not match the body"
    names = signed.split(";")
    canon_headers = "".join("%s:%s\n" % (n, (headers.get(n) or "").strip()) for n in names)
    pairs = []
    for part in query.split("&") if query else []:
        k, _, v = part.partition("=")
        pairs.append((urllib.parse.quote(urllib.parse.unquote(k), safe="-_.~"),
                      urllib.parse.quote(urllib.parse.unquote(v), safe="-_.~")))
    canon_query = "&".join("%s=%s" % kv for kv in sorted(pairs))
    canon_req = "\n".join([method, path, canon_query, canon_headers, signed, payload_hash])
    amz_date = headers.get("x-amz-date", "")
    scope = "%s/%s/s3/aws4_request" % (date, region)
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope,
                         hashlib.sha256(canon_req.encode()).hexdigest()])

    def h(key, msg):
        return hmac.new(key, msg.encode(), hashlib.sha256).digest()
    k = h(h(h(h(("AWS4" + SPACES_SK).encode(), date), region), "s3"), "aws4_request")
    want = hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(want, sig):
        return False, "SignatureDoesNotMatch"
    for required in ("host", "x-amz-date", "x-amz-content-sha256"):
        if required not in names:
            return False, "%s is not signed" % required
    for hn in headers.keys():
        if hn.lower().startswith("x-amz-") and hn.lower() not in names:
            return False, "%s is not signed" % hn.lower()
    return True, ""


def s3_err(code, message):
    return ("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>%s</Code><Message>%s</Message></Error>"
            % (code, message)).encode()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", ctype="application/json", extra=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        elif isinstance(body, str):
            body = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def handle_any(self, method):
        raw = self.body()
        parsed = urllib.parse.urlsplit(self.path)
        path, query = parsed.path, parsed.query
        with lock:
            if path.startswith("/_"):
                return self.control(method, path, raw)
            log.append("%s %s%s" % (method, path, ("?" + query) if query else ""))
            fs = ctl["fail_status"]
            if fs and ctl["fail_count"] != 0 and path.startswith(ctl["fail_prefix"]) and \
                    (not ctl["fail_methods"] or method in ctl["fail_methods"]):
                if ctl["fail_count"] > 0:
                    ctl["fail_count"] -= 1
                return self.reply(fs, {"id": "server_error", "message": "injected failure"})
            if path.startswith("/v2/"):
                if ctl["rate_limit"] > 0:
                    ctl["rate_limit"] -= 1
                    return self.reply(429, {"id": "too_many_requests", "message": "API rate limit exceeded"},
                                      extra={"Retry-After": str(ctl["retry_after"])})
                if self.headers.get("Authorization") != "Bearer " + TOKEN:
                    return self.reply(401, {"id": "unauthorized", "message": "Unable to authenticate you"})
                data = {}
                if raw:
                    try:
                        data = json.loads(raw)
                    except ValueError:
                        return self.reply(400, {"id": "bad_request", "message": "invalid JSON"})
                return self.api(method, path, urllib.parse.parse_qs(query), data)
            hdrs = {k.lower(): v for k, v in self.headers.items()}
            ok, why = sigv4_ok(method, path, query, hdrs, raw)
            if not ok:
                return self.reply(403, s3_err("SignatureDoesNotMatch", why), "application/xml")
            return self.s3(method, path, query, hdrs, raw)

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PUT(self):
        self.handle_any("PUT")

    def do_PATCH(self):
        self.handle_any("PATCH")

    def do_DELETE(self):
        self.handle_any("DELETE")

    # ---- control ----
    def control(self, method, path, raw):
        data = json.loads(raw) if raw else {}
        if path == "/_ctl" and method == "POST":
            ctl.update(data)
            if data.get("fail_status") == 0:
                ctl["fail_count"] = 0
            return self.reply(200, ctl)
        if path == "/_log":
            if method == "POST":
                log.clear()
            return self.reply(200, log)
        if path == "/_state":
            return self.reply(200, {
                "droplets": {k: dict(public(v), user_data=v.get("_user_data", "")) for k, v in droplets.items()},
                "vpcs": vpcs, "firewalls": firewalls, "tags": sorted(tags),
                "projects": projects, "project_resources": project_res,
                "reserved_ips": reserved_ips,
                "spaces_keys": {k: public(v) for k, v in spaces_keys.items()},
                "buckets": buckets})
        if path == "/_oob" and method == "POST":
            kind, ident = data.get("kind"), str(data.get("id"))
            store = {"firewall": firewalls, "droplet": droplets, "vpc": vpcs, "project": projects,
                     "key": spaces_keys, "bucket": buckets}.get(kind)
            if kind == "project_resources":
                project_res[ident].remove(data["remove"])
                return self.reply(200, {})
            if kind == "ssh_key":
                for k in ssh_keys:
                    if str(k["id"]) == ident:
                        k.update(data.get("set", {}))
                        return self.reply(200, k)
                return self.reply(404, {"message": "no such object"})
            if store is None or ident not in store:
                return self.reply(404, {"message": "no such object"})
            store[ident].update(data.get("set", {}))
            return self.reply(200, public(store[ident]))
        return self.reply(404, {"message": "unknown control path"})

    # ---- pagination ----
    def page(self, key, items, q, path):
        per = int((q.get("per_page") or ["20"])[0])
        per = max(1, min(per, int(ctl["page_size"])))
        page = int((q.get("page") or ["1"])[0])
        chunk = items[(page - 1) * per:page * per]
        out = {key: chunk, "links": {}, "meta": {"total": len(items)}}
        if page * per < len(items):
            host = self.headers.get("Host")
            out["links"] = {"pages": {"next": "http://%s%s?page=%d&per_page=%d" % (host, path, page + 1, per)}}
        return self.reply(200, out)

    # ---- the API ----
    def api(self, method, path, q, data):
        p = path[len("/v2"):].rstrip("/")
        seg = p.strip("/").split("/")

        def nf():
            return self.reply(404, {"id": "not_found", "message": "The resource you were accessing could not be found."})

        # tags
        if seg[0] == "tags":
            if len(seg) == 1:
                if method == "POST":
                    name = data.get("name", "")
                    if not re.match(r"^[A-Za-z0-9:_-]{1,255}$", name):
                        return self.reply(422, {"id": "unprocessable_entity", "message": "bad tag name"})
                    tags.setdefault(name, {"name": name})
                    return self.reply(201, {"tag": {"name": name, "resources": {}}})
                return self.page("tags", [{"name": t} for t in sorted(tags)], q, path)
            name = urllib.parse.unquote(seg[1])
            if name not in tags:
                return nf()
            if len(seg) == 2:
                if method == "DELETE":
                    del tags[name]
                    for d in droplets.values():
                        if name in d["tags"]:
                            d["tags"].remove(name)
                    return self.reply(204)
                return self.reply(200, {"tag": {"name": name, "resources": {}}})
            if seg[2] == "resources":
                for r in data.get("resources", []):
                    d = droplets.get(str(r.get("resource_id")))
                    if d is None:
                        return nf()
                    if method == "POST" and name not in d["tags"]:
                        d["tags"].append(name)
                    if method == "DELETE" and name in d["tags"]:
                        d["tags"].remove(name)
                return self.reply(204)
            return nf()

        # vpcs
        if seg[0] == "vpcs":
            if len(seg) == 1 and method == "POST":
                for v in vpcs.values():
                    if v["name"] == data.get("name") and v["region"] == data.get("region"):
                        return self.reply(409, {"id": "conflict", "message": "a VPC with this name exists"})
                vid = str(uuid.uuid4())
                v = {"id": vid, "urn": "do:vpc:" + vid, "name": data["name"], "region": data["region"],
                     "ip_range": data.get("ip_range") or "10.%d.0.0/20" % (len(vpcs) + 100),
                     "description": data.get("description", ""), "default": False, "created_at": now()}
                vpcs[vid] = v
                return self.reply(201, {"vpc": v})
            if len(seg) == 2:
                v = vpcs.get(seg[1])
                if v is None:
                    return nf()
                if method == "DELETE":
                    if any(d.get("vpc_uuid") == seg[1] for d in droplets.values()):
                        return self.reply(409, {"id": "conflict", "message": "Can not delete VPC with members"})
                    del vpcs[seg[1]]
                    return self.reply(204)
                if method in ("PATCH", "PUT"):
                    for k in ("name", "description"):
                        if k in data:
                            v[k] = data[k]
                return self.reply(200, {"vpc": v})
            return nf()

        # firewalls
        if seg[0] == "firewalls":
            def fw_from(data, fid):
                return {"id": fid, "name": data.get("name"), "status": "succeeded", "created_at": now(),
                        "inbound_rules": norm_rules(data.get("inbound_rules"), "sources"),
                        "outbound_rules": norm_rules(data.get("outbound_rules"), "destinations"),
                        "droplet_ids": [int(x) for x in data.get("droplet_ids") or []],
                        "tags": list(data.get("tags") or []), "pending_changes": []}
            if len(seg) == 1 and method == "POST":
                if not data.get("name"):
                    return self.reply(422, {"id": "unprocessable_entity", "message": "name is required"})
                fid = str(uuid.uuid4())
                firewalls[fid] = fw_from(data, fid)
                return self.reply(202, {"firewall": firewalls[fid]})
            if len(seg) == 2:
                f = firewalls.get(seg[1])
                if f is None:
                    return nf()
                if method == "DELETE":
                    del firewalls[seg[1]]
                    return self.reply(204)
                if method == "PUT":
                    firewalls[seg[1]] = fw_from(data, seg[1])
                    return self.reply(200, {"firewall": firewalls[seg[1]]})
                return self.reply(200, {"firewall": f})
            return nf()

        # droplets
        if seg[0] == "droplets":
            if len(seg) == 1 and method == "POST":
                for k in ("name", "region", "size", "image"):
                    if not data.get(k):
                        return self.reply(422, {"id": "unprocessable_entity", "message": "%s is required" % k})
                if data.get("vpc_uuid") and data["vpc_uuid"] not in vpcs:
                    return self.reply(422, {"id": "unprocessable_entity", "message": "unknown vpc"})
                if len(data.get("user_data") or "") > 64 * 1024:
                    # DigitalOcean's documented limit.
                    return self.reply(422, {"id": "unprocessable_entity", "message": "user_data is limited to 64 KiB"})
                seq["droplet"] += 1
                did = seq["droplet"]
                for t in data.get("tags") or []:
                    tags.setdefault(t, {"name": t})
                feats = ["private_networking"]
                for f in ("monitoring", "ipv6", "backups"):
                    if data.get(f):
                        feats.append(f)
                img = data["image"]
                d = {"id": did, "name": data["name"], "status": "new", "size_slug": data["size"],
                     "region": {"slug": data["region"]},
                     "image": {"id": img if isinstance(img, int) else 7000 + len(str(img)),
                               "slug": None if isinstance(img, int) else img},
                     "vpc_uuid": data.get("vpc_uuid") or "default-vpc-" + data["region"],
                     "tags": list(data.get("tags") or []), "features": feats,
                     "networks": {"v4": [{"ip_address": "203.0.113.%d" % (did % 250), "type": "public"},
                                         {"ip_address": "10.10.0.%d" % (did % 250), "type": "private"}],
                                  "v6": [{"ip_address": "2001:db8::%x" % did, "type": "public"}] if data.get("ipv6") else []},
                     "created_at": now(),
                     "_user_data": data.get("user_data", ""), "_ssh_keys": data.get("ssh_keys", []), "_gets": 0}
                droplets[str(did)] = d
                return self.reply(202, {"droplet": droplet_view(d), "links": {"actions": []}})
            if len(seg) >= 2:
                d = droplets.get(seg[1])
                if d is None:
                    return nf()
                if len(seg) == 2:
                    if method == "DELETE":
                        del droplets[seg[1]]
                        unassign_urn("do:droplet:" + seg[1])
                        for ip in reserved_ips.values():
                            if str(ip.get("droplet_id")) == seg[1]:
                                ip["droplet_id"] = None
                        return self.reply(204)
                    d["_gets"] += 1
                    if d["status"] == "new" and d["_gets"] >= 2:
                        d["status"] = "active"
                    return self.reply(200, {"droplet": droplet_view(d)})
                if seg[2] == "actions" and method == "POST":
                    t = data.get("type")
                    if t == "rename":
                        d["name"] = data["name"]
                    elif t == "resize":
                        if d["status"] != "off":
                            return self.reply(422, {"id": "unprocessable_entity", "message": "Droplet must be powered off to resize"})
                        d["size_slug"] = data["size"]
                    elif t in ("power_off", "shutdown"):
                        d["status"] = "off"
                    elif t == "power_on":
                        d["status"] = "active"
                    elif t == "enable_backups":
                        d["features"].append("backups")
                    elif t == "disable_backups":
                        d["features"] = [f for f in d["features"] if f != "backups"]
                    elif t == "enable_ipv6":
                        d["features"].append("ipv6")
                    else:
                        return self.reply(422, {"id": "unprocessable_entity", "message": "unknown action"})
                    return self.reply(201, {"action": public(new_action(t, d["id"]))})
            return nf()

        if seg[0] == "actions" and len(seg) == 2:
            a = actions.get(seg[1])
            if a is None:
                return nf()
            a["_gets"] += 1
            a["status"] = "completed"
            return self.reply(200, {"action": public(a)})

        # reserved IPs
        if seg[0] == "reserved_ips":
            if len(seg) == 1 and method == "POST":
                seq["ip"] += 1
                ip = "192.0.2.%d" % seq["ip"]
                reserved_ips[ip] = {"ip": ip, "region": data.get("region"), "droplet_id": None}
                return self.reply(202, {"reserved_ip": self.rip_view(ip)})
            if len(seg) >= 2:
                ip = seg[1]
                if ip not in reserved_ips:
                    return nf()
                if len(seg) == 2:
                    if method == "DELETE":
                        del reserved_ips[ip]
                        unassign_urn("do:floatingip:" + ip)
                        return self.reply(204)
                    return self.reply(200, {"reserved_ip": self.rip_view(ip)})
                if seg[2] == "actions" and method == "POST":
                    t = data.get("type")
                    if t == "assign":
                        if str(data.get("droplet_id")) not in droplets:
                            return self.reply(422, {"id": "unprocessable_entity", "message": "unknown droplet"})
                        reserved_ips[ip]["droplet_id"] = data["droplet_id"]
                    elif t == "unassign":
                        if reserved_ips[ip]["droplet_id"] is None:
                            return self.reply(422, {"id": "unprocessable_entity", "message": "not assigned"})
                        reserved_ips[ip]["droplet_id"] = None
                    else:
                        return self.reply(422, {"id": "unprocessable_entity", "message": "unknown action"})
                    return self.reply(201, {"action": public(new_action(t, ip, "reserved_ip"))})
            return nf()

        # projects
        if seg[0] == "projects":
            if len(seg) == 1 and method == "POST":
                if not data.get("name") or not data.get("purpose"):
                    return self.reply(422, {"id": "unprocessable_entity", "message": "name and purpose are required"})
                pid = str(uuid.uuid4())
                projects[pid] = {"id": pid, "name": data["name"], "description": data.get("description", ""),
                                 "purpose": data["purpose"], "environment": data.get("environment", ""),
                                 "is_default": False, "created_at": now()}
                project_res[pid] = []
                return self.reply(201, {"project": projects[pid]})
            if len(seg) >= 2:
                pid = DEFAULT_PROJECT if seg[1] == "default" else seg[1]
                if pid not in projects:
                    return nf()
                if len(seg) == 2:
                    if method == "DELETE":
                        if project_res[pid]:
                            return self.reply(412, {"id": "precondition_failed", "message": "cannot delete a project with resources"})
                        del projects[pid]
                        del project_res[pid]
                        return self.reply(204)
                    if method in ("PATCH", "PUT"):
                        for k in ("name", "description", "purpose", "environment", "is_default"):
                            if k in data:
                                projects[pid][k] = data[k]
                        if data.get("is_default"):
                            for other in projects.values():
                                if other["id"] != pid:
                                    other["is_default"] = False
                    return self.reply(200, {"project": projects[pid]})
                if seg[2] == "resources":
                    if method == "POST":
                        urns = data.get("resources", [])
                        for u in urns:
                            if not urn_exists(u):
                                return nf()
                        for u in urns:
                            unassign_urn(u)
                            project_res[pid].append(u)
                        return self.reply(200, {"resources": [{"urn": u, "assigned_at": now(), "status": "ok"} for u in urns]})
                    return self.page("resources", [{"urn": u, "assigned_at": now()} for u in project_res[pid]], q, path)
            return nf()

        # account SSH keys
        if seg[0] == "account" and len(seg) >= 2 and seg[1] == "keys":
            if len(seg) == 2:
                return self.page("ssh_keys", ssh_keys, q, path)
            for k in ssh_keys:
                if str(k["id"]) == seg[2] or k["fingerprint"] == seg[2]:
                    return self.reply(200, {"ssh_key": k})
            return nf()

        # Spaces keys
        if seg[0] == "spaces" and len(seg) >= 2 and seg[1] == "keys":
            if len(seg) == 2 and method == "POST":
                seq["key"] += 1
                ak = "DO00MOCKKEY%05d" % seq["key"]
                secret = "mock-spaces-s3cret-%d" % seq["key"]
                spaces_keys[ak] = {"name": data.get("name"), "access_key": ak, "grants": data.get("grants", []),
                                   "created_at": now(), "_secret": secret}
                return self.reply(201, {"key": dict(public(spaces_keys[ak]), secret_key=secret)})
            if len(seg) == 3:
                k = spaces_keys.get(seg[2])
                if k is None:
                    return nf()
                if method == "DELETE":
                    del spaces_keys[seg[2]]
                    return self.reply(204)
                if method in ("PUT", "PATCH"):
                    for f in ("name", "grants"):
                        if f in data:
                            k[f] = data[f]
                return self.reply(200, {"key": public(k)})
            return nf()

        return nf()

    def rip_view(self, ip):
        r = reserved_ips[ip]
        d = droplets.get(str(r["droplet_id"])) if r["droplet_id"] is not None else None
        return {"ip": ip, "region": {"slug": r["region"]}, "droplet": droplet_view(d) if d else None, "locked": False}

    # ---- Spaces ----
    def s3(self, method, path, query, hdrs, raw):
        name = urllib.parse.unquote(path.strip("/"))
        b = buckets.get(name)
        sub = query.split("=")[0] if query else ""
        xml = "application/xml"
        if sub == "" and method == "PUT":
            if b is not None:
                return self.reply(409, s3_err("BucketAlreadyExists", "exists"), xml)
            region = re.search(r"<LocationConstraint>([^<]*)</LocationConstraint>", raw.decode() or "")
            buckets[name] = {"region": region.group(1) if region else "", "acl": hdrs.get("x-amz-acl", "private"),
                             "versioning": "", "lifecycle": "", "objects": 0}
            return self.reply(200, b"", xml)
        if b is None:
            return self.reply(404, s3_err("NoSuchBucket", "The specified bucket does not exist"), xml)
        if sub == "" and method == "DELETE":
            if b["objects"]:
                return self.reply(409, s3_err("BucketNotEmpty", "The bucket you tried to delete is not empty"), xml)
            del buckets[name]
            unassign_urn("do:space:" + name)
            return self.reply(204, b"", xml)
        if sub == "versioning":
            if method == "PUT":
                m = re.search(r"<Status>([^<]*)</Status>", raw.decode())
                b["versioning"] = m.group(1) if m else ""
                return self.reply(200, b"", xml)
            st = "<Status>%s</Status>" % b["versioning"] if b["versioning"] else ""
            return self.reply(200, "<VersioningConfiguration>%s</VersioningConfiguration>" % st, xml)
        if sub == "acl":
            if method == "PUT":
                b["acl"] = hdrs.get("x-amz-acl", "private")
                return self.reply(200, b"", xml)
            grants = ("<Grant><Grantee xsi:type=\"CanonicalUser\"><ID>owner</ID></Grantee>"
                      "<Permission>FULL_CONTROL</Permission></Grant>")
            if b["acl"] == "public-read":
                grants += ("<Grant><Grantee xsi:type=\"Group\"><URI>http://acs.amazonaws.com/groups/global/AllUsers</URI>"
                           "</Grantee><Permission>READ</Permission></Grant>")
            return self.reply(200, "<AccessControlPolicy><Owner><ID>owner</ID></Owner><AccessControlList>%s"
                              "</AccessControlList></AccessControlPolicy>" % grants, xml)
        if sub == "lifecycle":
            if method == "PUT":
                want = base64.b64encode(hashlib.md5(raw).digest()).decode()
                if hdrs.get("content-md5") != want:
                    return self.reply(400, s3_err("InvalidDigest", "Content-MD5 missing or wrong"), xml)
                b["lifecycle"] = raw.decode()
                return self.reply(200, b"", xml)
            if method == "DELETE":
                b["lifecycle"] = ""
                return self.reply(204, b"", xml)
            if not b["lifecycle"]:
                return self.reply(404, s3_err("NoSuchLifecycleConfiguration", "none"), xml)
            return self.reply(200, b["lifecycle"], xml)
        return self.reply(400, s3_err("NotImplemented", "mock"), xml)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


Server(("127.0.0.1", PORT), Handler).serve_forever()
