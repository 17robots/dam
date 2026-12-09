#!/usr/bin/env python3
"""Stateful mock dam HTTP provider with failure switches, for the scripts/smoke*.sh suites.

Usage: mock_provider.py PORT

Speaks the dam provider protocol (POST /read, /create, /update, /delete).
Test control:
  POST /_ctl  JSON object merged into the switches below
    fail_read: bool          /read answers HTTP 503 {"error": ...}
    create_reply: str|null   raw body returned by /create (e.g. "{}", "[]")
    fail_create: [address]   /create answers HTTP 500 for these addresses
    fail_delete: [address]   /delete answers HTTP 500 for these addresses
  GET  /_log  JSON list of {"op", "address", "provider_id", "props"} seen so far
  GET  /_gets how many GET /info and /health requests were served
  POST /_reset  forget objects, log and switches
Kinds ending in ".vm" also output ip = 10.0.1.42 (a value other resources can read).
Kinds ending in ".secret" return a fresh {"token": "eph-s3cret-<n>"} ONLY in ephemeral_outputs on
create (like dial.token or door.connector), so stacks can test secrets that flow into other props.
"""
import http.server
import json
import sys

port = int(sys.argv[1])
objects = {}
log = []
ctl = {}
counter = [0]
gets = [0]


def reset():
    objects.clear()
    log.clear()
    ctl.clear()
    ctl.update({"fail_read": False, "create_reply": None, "fail_create": [], "fail_delete": []})


reset()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/health", "/info"):
            gets[0] += 1
        if self.path == "/_log":
            self._send(log)
        elif self.path == "/_gets":
            self._send(gets[0])
        elif self.path == "/health":
            self._send({"status": "ok"})
        elif self.path == "/info":
            # cloud.vm's `token` only authenticates: rotating it plans nothing.
            self._send({"credentials": {"cloud.vm": ["token"]}, "replace_on": {}})
        else:
            self._send({"error": "not found"}, 404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode() or "{}"
        if self.path == "/_ctl":
            ctl.update(json.loads(raw))
            self._send({"ok": True})
            return
        if self.path == "/_reset":
            reset()
            self._send({"ok": True})
            return
        req = json.loads(raw)
        addr = req.get("address", "")
        kind = req.get("kind", "")
        pid = req.get("provider_id", "")
        props = req.get("props", {})
        op = self.path.lstrip("/")
        log.append({"op": op, "address": addr, "provider_id": pid, "props": props})

        if self.path == "/read":
            if ctl["fail_read"]:
                self._send({"error": "upstream API unavailable (mock 503)"}, 503)
                return
            item = objects.get(pid)
            if item is None:
                self._send({"exists": False, "drifted": True, "provider_id": pid, "outputs": {}})
            else:
                self._send({"exists": True, "drifted": False, "provider_id": pid, "outputs": item["outputs"]})
        elif self.path == "/create":
            if ctl["create_reply"] is not None:
                self._send_raw(ctl["create_reply"].encode())
                return
            if addr in ctl["fail_create"]:
                self._send({"error": f"create {addr} refused (mock)"}, 500)
                return
            counter[0] += 1
            new_id = f"{kind.replace('.', '-')}-{counter[0]}"
            outs = {"id": new_id}
            if kind.endswith(".vm"):
                outs["ip"] = "10.0.1.42"
            objects[new_id] = {"address": addr, "props": props, "outputs": outs}
            reply = {"exists": True, "provider_id": new_id, "outputs": outs}
            if kind.endswith(".secret"):
                reply["ephemeral_outputs"] = {"token": f"eph-s3cret-{counter[0]}"}
            self._send(reply)
        elif self.path == "/update":
            item = objects.setdefault(pid, {"address": addr, "outputs": {"id": pid}})
            item["props"] = props
            self._send({"exists": True, "provider_id": pid, "outputs": item["outputs"]})
        elif self.path == "/delete":
            if addr in ctl["fail_delete"] or any(addr.startswith(a + "#") for a in ctl["fail_delete"]):
                self._send({"error": f"delete {addr} refused (mock)"}, 500)
                return
            objects.pop(pid, None)
            self._send({"exists": False, "provider_id": pid, "outputs": {}})
        else:
            self._send({"error": f"unknown path {self.path}"}, 404)

    def _send(self, payload, status=200):
        self._send_raw(json.dumps(payload).encode(), status)

    def _send_raw(self, body, status=200):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass


http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
