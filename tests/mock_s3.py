#!/usr/bin/env python3
"""In-memory path-style S3 mock for dam's remote state, for scripts/smoke_state.sh and smoke_project.sh.

Usage: mock_s3.py PORT

GET/PUT/DELETE /<bucket>/<key>; PUT with `If-None-Match: *` answers 412 when the
object exists (dam's lock), and PUT with `If-Match: <etag>` answers 412 unless the
object exists with that ETag (a lock takeover); DELETE with `If-Match` likewise.
GET and PUT answer with the object's ETag (a new one for every version), and
every answer has a Date header (the endpoint's clock). Signatures are not checked.
Test control:
  POST /_ctl {"fail_get": N}  GETs of non-lock objects answer HTTP N (0 = off)
  POST /_ctl {"deny_missing": true}  GETs of missing objects answer 403, as S3 does
                              for credentials without s3:ListBucket
  POST /_ctl {"ignore_if_none_match": true}  PUT ignores If-None-Match (an endpoint
                              whose lock would not work)
  POST /_ctl {"if_none_match_status": N}  conditional PUTs of existing objects answer N
  POST /_ctl {"ignore_if_match": true}  PUT ignores If-Match
  POST /_ctl {"no_etag": true}  no ETag headers
  POST /_ctl {"date_offset": N}  the Date header runs N seconds ahead (a clock skew)
  GET  /_keys                 the stored keys, as a JSON list
  GET  /_has/<bucket>/<key>   200 if the object exists, else 404
  GET  /_last_key             the access key id of the last signed request
  GET  /_count                how many requests (any method, any path but /_*) were served
"""
import http.server
import json
import sys
import time

port = int(sys.argv[1])
store = {}
ctl = {"fail_get": 0, "deny_missing": False, "ignore_if_none_match": False, "if_none_match_status": 412,
       "ignore_if_match": False, "no_etag": False, "date_offset": 0}
etags = {}
versions = [0]


def new_etag(path):
    versions[0] += 1
    etags[path] = '"v%d"' % versions[0]
    return etags[path]


last = {"key": ""}
served = [0]


def count(path):
    if not path.startswith("/_"):
        served[0] += 1


def note_key(headers):
    auth = headers.get("Authorization", "")
    if "Credential=" in auth:
        last["key"] = auth.split("Credential=", 1)[1].split("/", 1)[0]


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        count(self.path)
        if self.path == "/_count":
            self._reply(200, str(served[0]).encode())
            return
        if self.path == "/_last_key":
            self._reply(200, last["key"].encode())
            return
        note_key(self.headers)
        if self.path == "/_keys":
            self._reply(200, json.dumps(sorted(store)).encode())
            return
        if self.path.startswith("/_has/"):
            key = self.path[len("/_has"):]
            self._reply(200 if key in store else 404)
            return
        if ctl["fail_get"] and not self.path.endswith(".lock"):
            self._reply(ctl["fail_get"], b"<Error><Code>InternalError</Code></Error>")
            return
        if self.path in store:
            self._reply(200, store[self.path], etags.get(self.path))
        elif ctl["deny_missing"]:
            self._reply(403, b"<Error><Code>AccessDenied</Code></Error>")
        else:
            self._reply(404, b"<Error><Code>NoSuchKey</Code></Error>")

    def do_PUT(self):
        count(self.path)
        note_key(self.headers)
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.headers.get("If-None-Match") == "*" and self.path in store and not ctl["ignore_if_none_match"]:
            self._reply(ctl["if_none_match_status"])
            return
        want = self.headers.get("If-Match")
        if want is not None and not ctl["ignore_if_match"] and (self.path not in store or etags.get(self.path) != want):
            self._reply(412)
            return
        store[self.path] = body
        self._reply(200, b"", new_etag(self.path))

    def do_DELETE(self):
        count(self.path)
        want = self.headers.get("If-Match")
        if want is not None and not ctl["ignore_if_match"] and self.path in store and etags.get(self.path) != want:
            self._reply(412)
            return
        store.pop(self.path, None)
        etags.pop(self.path, None)
        self._reply(204)

    def do_POST(self):
        count(self.path)
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.path == "/_ctl":
            ctl.update(json.loads(body or b"{}"))
            self._reply(200, b"{}")
        else:
            self._reply(404)

    def _reply(self, status, body=b"", etag=None):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        if etag and not ctl["no_etag"]:
            self.send_header("ETag", etag)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def date_time_string(self, timestamp=None):
        return super().date_time_string(time.time() + ctl["date_offset"])

    def log_message(self, *a):
        pass


http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
