#!/usr/bin/env python3
"""In-memory path-style S3 mock for dam's remote state, for scripts/smoke_engine_fixes.sh.

Usage: mock_s3.py PORT

GET/PUT/DELETE /<bucket>/<key>; PUT with `If-None-Match: *` answers 412 when the
object exists (dam's lock). Signatures are not checked.
Test control:
  POST /_ctl {"fail_get": N}  GETs of non-lock objects answer HTTP N (0 = off)
  POST /_ctl {"deny_missing": true}  GETs of missing objects answer 403, as S3 does
                              for credentials without s3:ListBucket
  GET  /_has/<bucket>/<key>   200 if the object exists, else 404
  GET  /_last_key             the access key id of the last signed request
"""
import http.server
import json
import sys

port = int(sys.argv[1])
store = {}
ctl = {"fail_get": 0, "deny_missing": False}


last = {"key": ""}


def note_key(headers):
    auth = headers.get("Authorization", "")
    if "Credential=" in auth:
        last["key"] = auth.split("Credential=", 1)[1].split("/", 1)[0]


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/_last_key":
            self._reply(200, last["key"].encode())
            return
        note_key(self.headers)
        if self.path.startswith("/_has/"):
            key = self.path[len("/_has"):]
            self._reply(200 if key in store else 404)
            return
        if ctl["fail_get"] and not self.path.endswith(".lock"):
            self._reply(ctl["fail_get"], b"<Error><Code>InternalError</Code></Error>")
            return
        if self.path in store:
            self._reply(200, store[self.path])
        elif ctl["deny_missing"]:
            self._reply(403, b"<Error><Code>AccessDenied</Code></Error>")
        else:
            self._reply(404, b"<Error><Code>NoSuchKey</Code></Error>")

    def do_PUT(self):
        note_key(self.headers)
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.headers.get("If-None-Match") == "*" and self.path in store:
            self._reply(412)
            return
        store[self.path] = body
        self._reply(200)

    def do_DELETE(self):
        store.pop(self.path, None)
        self._reply(204)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.path == "/_ctl":
            ctl.update(json.loads(body or b"{}"))
            self._reply(200, b"{}")
        else:
            self._reply(404)

    def _reply(self, status, body=b""):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def log_message(self, *a):
        pass


http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
