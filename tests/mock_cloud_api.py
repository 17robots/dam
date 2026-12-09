#!/usr/bin/env python3
"""Mock Cloudflare / AWS / GCP API with a switchable failure status, for
scripts/smoke_engine_fixes.sh (checks that provider plugins report API errors
as errors, and only a definite "not found" as a missing object).

Usage: mock_cloud_api.py PORT

Every request gets a canned success reply until switched:
  POST /_ctl {"status": N, "body": "..."}   answer HTTP N with that body (N = 0: back to success)

Route53 (/2013-04-01/hostedzone/<zone>/rrset) is stateful: change batches
(CREATE/UPSERT/DELETE, where DELETE must repeat the record exactly, as on AWS)
and ListResourceRecordSets (?name=&type=&maxitems=).
  GET /_r53   JSON list of the record sets held (POST /_r53 forgets them all)
"""
import http.server
import json
import re
import sys
import urllib.parse
import xml.etree.ElementTree as ET

port = int(sys.argv[1])
ctl = {"status": 0, "body": ""}

CF_OK = json.dumps({
    "success": True,
    "result": {"id": "rec-1", "name": "www.example.com", "type": "A", "content": "1.2.3.4"},
}).encode()
GCP_OK = json.dumps({"name": "net-1", "id": "123"}).encode()
AWS_OK = (b"<DescribeVpcsResponse><vpcSet><item><vpcId>vpc-1</vpcId>"
          b"<cidrBlock>10.0.0.0/16</cidrBlock></item></vpcSet></DescribeVpcsResponse>")

R53_PATH = re.compile(r"^/2013-04-01/hostedzone/([^/?]+)/rrset/?(?:\?(.*))?$")
# (zone, name with trailing dot, type) -> {"ttl": str, "values": [str]}
r53 = {}


def fqdn(name):
    return name if name.endswith(".") else name + "."


def local(tag):
    return tag.rsplit("}", 1)[-1]


def child(el, name):
    for c in el:
        if local(c.tag) == name:
            return c
    return None


def r53_error(message):
    return ("<ErrorResponse><Error><Type>Sender</Type><Code>InvalidChangeBatch</Code>"
            "<Message>[%s]</Message></Error></ErrorResponse>" % message).encode()


def r53_change(zone, body):
    root = ET.fromstring(body)
    changes = child(child(root, "ChangeBatch"), "Changes")
    for ch in changes:
        action = child(ch, "Action").text
        rs = child(ch, "ResourceRecordSet")
        key = (zone, fqdn(child(rs, "Name").text), child(rs, "Type").text)
        ttl_el = child(rs, "TTL")
        rec = {"ttl": ttl_el.text if ttl_el is not None else "",
               "values": [child(r, "Value").text for r in child(rs, "ResourceRecords")]}
        if action == "DELETE":
            if key not in r53:
                return 400, r53_error("Tried to delete resource record set [name='%s', type='%s'] but it was not found" % key[1:])
            if r53[key] != rec:
                return 400, r53_error("Tried to delete resource record set [name='%s', type='%s'] but the values provided do not match the current values" % key[1:])
            del r53[key]
        elif action == "CREATE" and key in r53:
            return 400, r53_error("Tried to create resource record set [name='%s', type='%s'] but it already exists" % key[1:])
        else:
            r53[key] = rec
    return 200, b"<ChangeResourceRecordSetsResponse><ChangeInfo><Id>/change/C1</Id><Status>PENDING</Status></ChangeInfo></ChangeResourceRecordSetsResponse>"


def r53_list(zone, query):
    q = urllib.parse.parse_qs(query or "")
    start = (fqdn(q.get("name", [""])[0]), q.get("type", [""])[0])
    limit = int(q.get("maxitems", ["100"])[0])
    keys = sorted(k for k in r53 if k[0] == zone and (k[1], k[2]) >= start)[:limit]
    out = ["<ListResourceRecordSetsResponse><ResourceRecordSets>"]
    for k in keys:
        rec = r53[k]
        vals = "".join("<ResourceRecord><Value>%s</Value></ResourceRecord>" % v for v in rec["values"])
        out.append("<ResourceRecordSet><Name>%s</Name><Type>%s</Type><TTL>%s</TTL><ResourceRecords>%s</ResourceRecords></ResourceRecordSet>"
                   % (k[1], k[2], rec["ttl"], vals))
    out.append("</ResourceRecordSets><IsTruncated>false</IsTruncated><MaxItems>%d</MaxItems></ListResourceRecordSetsResponse>" % limit)
    return 200, "".join(out).encode()


class H(http.server.BaseHTTPRequestHandler):
    def _handle(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.path == "/_ctl":
            ctl.update(json.loads(body or b"{}"))
            self._reply(200, b"{}")
            return
        if self.path == "/_r53":
            if self.command == "POST":
                r53.clear()
            self._reply(200, json.dumps([{"zone": k[0], "name": k[1], "type": k[2], **v} for k, v in sorted(r53.items())]).encode())
            return
        if ctl["status"]:
            self._reply(ctl["status"], ctl["body"].encode())
            return
        m = R53_PATH.match(self.path)
        if m:
            if self.command == "POST":
                self._reply(*r53_change(m.group(1), body))
            else:
                self._reply(*r53_list(m.group(1), m.group(2)))
            return
        if b"Action=" in body:
            self._reply(200, AWS_OK)
        elif self.path.startswith("/compute/"):
            self._reply(200, GCP_OK)
        else:
            self._reply(200, CF_OK)

    do_GET = _handle
    do_POST = _handle
    do_PUT = _handle
    do_DELETE = _handle

    def _reply(self, status, body=b""):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
