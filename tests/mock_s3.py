#!/usr/bin/env python3
"""In-memory path-style S3 mock for dam's remote state, for scripts/smoke_state.sh,
smoke_project.sh and smoke_interrupt.sh.

Usage: mock_s3.py PORT

GET/HEAD/PUT/DELETE /<bucket>/<key>; PUT with `If-None-Match: *` answers 412 when the
object exists (dam's lock), and PUT with `If-Match: <etag>` answers 412 unless the
object exists with that ETag (a lock takeover); DELETE with `If-Match` likewise.
Multipart uploads: POST ?uploads, PUT ?partNumber=N&uploadId=ID, POST ?uploadId=ID
(CompleteMultipartUpload, which takes If-Match and If-None-Match as PUT does) and
DELETE ?uploadId=ID (abort); an upload that is not completed is never visible.
GET and PUT answer with the object's ETag (a new one for every version), and
every answer has a Date header (the endpoint's clock). Signatures are not checked.
Requests are served concurrently (a renewal during a slow upload); each one's
check and write happen under one lock, so conditional writes stay atomic.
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
  POST /_ctl {"no_date": true}  no Date header
  POST /_ctl {"upload_rate": B}  bodies of state writes (not .lock or .probe objects)
                              are read at B bytes a second; with the server's small
                              receive buffer that is a slow uplink, and a client that
                              resets or goes away before the end stores nothing
  POST /_ctl {"drop_put": N}  the next N writes that make a state object visible (a
                              PUT, or a multipart upload's completion) are stored, and
                              the connection is closed without an answer
  POST /_ctl {"reject_conditional": N}  PUTs, DELETEs and completions with If-Match
                              or If-None-Match answer HTTP N (0 = off)
  POST /_ctl {"fail_lock_key": "AK"}  requests for .lock objects signed with access
                              key AK answer 503 ("" = off): that run cannot renew
  POST /_ctl {"deny_probe": true}  PUTs of .probe objects answer 403
  POST /_ctl {"commit_delay": S}  a write that makes a state object visible (a PUT,
                              or a completion) is committed S seconds after its request
                              was received, its condition checked then, whether or not
                              the client is still there (S3 finishing a request whose
                              client gave up)
  POST /_ctl {"complete_ignores_if_match": true}  completions ignore If-Match
  POST /_ctl {"fail_head": N}  the next N HEADs answer 503 (a transient error)
  POST /_ctl {"min_part_size": B}  a completion whose parts (but the last) are smaller
                              than B bytes answers 400 EntityTooSmall
  GET  /_keys                 the stored keys, as a JSON list
  GET  /_has/<bucket>/<key>   200 if the object exists, else 404
  GET  /_last_key             the access key id of the last signed request
  GET  /_count                how many requests (any method, any path but /_*) were served
  GET  /_multipart            {"completed": N, "aborted": N, "open": N} multipart uploads
"""
import http.server
import json
import re
import socket
import sys
import threading
import time
import urllib.parse

port = int(sys.argv[1])
store = {}
ctl = {"fail_get": 0, "deny_missing": False, "ignore_if_none_match": False, "if_none_match_status": 412,
       "ignore_if_match": False, "no_etag": False, "date_offset": 0, "no_date": False,
       "upload_rate": 0, "drop_put": 0, "reject_conditional": 0, "fail_lock_key": "",
       "deny_probe": False, "commit_delay": 0, "complete_ignores_if_match": False, "min_part_size": 0, "fail_head": 0}
mu = threading.Lock()
etags = {}
versions = [0]
uploads = {}
multipart = {"completed": 0, "aborted": 0}


def new_etag(path):
    versions[0] += 1
    etags[path] = '"v%d"' % versions[0]
    return etags[path]


last = {"key": ""}
served = [0]


def count(path):
    if not path.startswith("/_"):
        served[0] += 1


def key_of(headers):
    auth = headers.get("Authorization", "")
    if "Credential=" in auth:
        return auth.split("Credential=", 1)[1].split("/", 1)[0]
    return ""


def note_key(headers):
    k = key_of(headers)
    if k:
        last["key"] = k


def is_state(path):
    return not path.endswith(".lock") and ".probe" not in path and not path.startswith("/_")


def conditional(headers):
    return headers.get("If-Match") is not None or headers.get("If-None-Match") is not None


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def parse_request(self):
        ok = super().parse_request()
        if ok:
            parts = self.path.split("?", 1)
            self.key = parts[0]
            self.query = urllib.parse.parse_qs(parts[1], keep_blank_values=True) if len(parts) > 1 else {}
        return ok

    def _lock_denied(self):
        if ctl["fail_lock_key"] and self.key.endswith(".lock") and key_of(self.headers) == ctl["fail_lock_key"]:
            self._reply(503, b"<Error><Code>SlowDown</Code></Error>")
            return True
        return False

    def _body(self):
        """The request body, read at upload_rate for state writes; None if the client went away."""
        n = int(self.headers.get("Content-Length", "0"))
        rate = ctl["upload_rate"]
        if not rate or not is_state(self.key):
            return self.rfile.read(n)
        got = b""
        while len(got) < n:
            try:
                chunk = self.rfile.read(min(1024, n - len(got)))
            except OSError:  # a reset: the client gave up
                return None
            if not chunk:
                return None
            got += chunk
            time.sleep(len(chunk) / rate)
        return got

    def do_GET(self):
        with mu:
            self._get()

    def do_HEAD(self):
        with mu:
            count(self.path)
            if ctl["fail_head"]:
                ctl["fail_head"] -= 1
                self._reply(503, head=True)
            elif self.key in store:
                self._reply(200, store[self.key], etags.get(self.key), head=True)
            else:
                self._reply(404, head=True)

    def _late(self):
        """Waits commit_delay for a state write that makes an object visible."""
        if ctl["commit_delay"] and is_state(self.key) and "partNumber" not in self.query:
            time.sleep(ctl["commit_delay"])

    def do_PUT(self):
        if self._lock_denied():
            return
        body = self._body()
        if body is None:
            return
        self._late()
        with mu:
            self._put(body)

    def do_DELETE(self):
        if self._lock_denied():
            return
        with mu:
            self._delete()

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if "uploadId" in self.query:
            self._late()
        with mu:
            self._post(body)

    def _get(self):
        count(self.path)
        if self.path == "/_count":
            self._reply(200, str(served[0]).encode())
            return
        if self.path == "/_last_key":
            self._reply(200, last["key"].encode())
            return
        if self.path == "/_multipart":
            self._reply(200, json.dumps(dict(multipart, open=len(uploads))).encode())
            return
        note_key(self.headers)
        if self.path == "/_keys":
            self._reply(200, json.dumps(sorted(store)).encode())
            return
        if self.path.startswith("/_has/"):
            key = self.path[len("/_has"):]
            self._reply(200 if key in store else 404)
            return
        if self._lock_denied():
            return
        if ctl["fail_get"] and not self.key.endswith(".lock"):
            self._reply(ctl["fail_get"], b"<Error><Code>InternalError</Code></Error>")
            return
        if self.key in store:
            self._reply(200, store[self.key], etags.get(self.key))
        elif ctl["deny_missing"]:
            self._reply(403, b"<Error><Code>AccessDenied</Code></Error>")
        else:
            self._reply(404, b"<Error><Code>NoSuchKey</Code></Error>")

    def _precondition(self, completion=False):
        """The status a conditional write gets, or 0 when it may go ahead."""
        if ctl["reject_conditional"] and conditional(self.headers):
            return ctl["reject_conditional"]
        if self.headers.get("If-None-Match") == "*" and self.key in store and not ctl["ignore_if_none_match"]:
            return ctl["if_none_match_status"]
        want = self.headers.get("If-Match")
        ignore = ctl["ignore_if_match"] or (completion and ctl["complete_ignores_if_match"])
        if want is not None and not ignore and (self.key not in store or etags.get(self.key) != want):
            return 412
        return 0

    def _store(self, body):
        store[self.key] = body
        etag = new_etag(self.key)
        if ctl["drop_put"] and is_state(self.key):
            ctl["drop_put"] -= 1
            self.close_connection = True
            return None
        return etag

    def _put(self, body):
        count(self.path)
        note_key(self.headers)
        if "partNumber" in self.query:
            up = uploads.get(self.query.get("uploadId", [""])[0])
            if up is None or up["key"] != self.key:
                self._reply(404, b"<Error><Code>NoSuchUpload</Code></Error>")
                return
            n = int(self.query["partNumber"][0])
            up["parts"][n] = body
            self._reply(200, b"", '"p%d-%d"' % (n, len(body)))
            return
        if ctl["deny_probe"] and ".probe" in self.key:
            self._reply(403, b"<Error><Code>AccessDenied</Code></Error>")
            return
        status = self._precondition()
        if status:
            self._reply(status, b"<Error><Code>PreconditionFailed</Code></Error>")
            return
        etag = self._store(body)
        if etag is not None:
            self._reply(200, b"", etag)

    def _delete(self):
        count(self.path)
        if "uploadId" in self.query:
            if uploads.pop(self.query["uploadId"][0], None) is not None:
                multipart["aborted"] += 1
            self._reply(204)
            return
        if ctl["reject_conditional"] and conditional(self.headers):
            self._reply(ctl["reject_conditional"], b"<Error><Code>NotImplemented</Code></Error>")
            return
        want = self.headers.get("If-Match")
        if want is not None and not ctl["ignore_if_match"] and self.key in store and etags.get(self.key) != want:
            self._reply(412)
            return
        store.pop(self.key, None)
        etags.pop(self.key, None)
        self._reply(204)

    def _post(self, body):
        count(self.path)
        if self.path == "/_ctl":
            ctl.update(json.loads(body or b"{}"))
            self._reply(200, b"{}")
            return
        note_key(self.headers)
        if "uploads" in self.query:
            upload_id = "up.%d/%d+x" % (len(uploads) + multipart["completed"] + multipart["aborted"] + 1, versions[0])
            uploads[upload_id] = {"key": self.key, "parts": {}}
            xml = "<InitiateMultipartUploadResult><UploadId>%s</UploadId></InitiateMultipartUploadResult>" % upload_id
            self._reply(200, xml.encode())
            return
        if "uploadId" in self.query:
            upload_id = self.query["uploadId"][0]
            up = uploads.get(upload_id)
            if up is None or up["key"] != self.key:
                self._reply(404, b"<Error><Code>NoSuchUpload</Code></Error>")
                return
            status = self._precondition(completion=True)
            if status:
                self._reply(status, b"<Error><Code>PreconditionFailed</Code></Error>")
                return
            order = [int(n) for n in re.findall(rb"<PartNumber>(\d+)</PartNumber>", body)]
            if not order or any(n not in up["parts"] for n in order):
                self._reply(400, b"<Error><Code>InvalidPart</Code></Error>")
                return
            if any(len(up["parts"][n]) < ctl["min_part_size"] for n in order[:-1]):
                self._reply(400, b"<Error><Code>EntityTooSmall</Code><Message>Your proposed upload is smaller than the minimum allowed size</Message></Error>")
                return
            del uploads[upload_id]
            multipart["completed"] += 1
            etag = self._store(b"".join(up["parts"][n] for n in order))
            if etag is not None:
                xml = "<CompleteMultipartUploadResult><Key>%s</Key><ETag>%s</ETag></CompleteMultipartUploadResult>" % (
                    self.key, etag.replace('"', "&quot;"))
                self._reply(200, xml.encode())
            return
        self._reply(404)

    def _reply(self, status, body=b"", etag=None, head=False):
        try:
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            if etag and not ctl["no_etag"]:
                self.send_header("ETag", etag)
            self.end_headers()
            if body and not head:
                self.wfile.write(body)
        except OSError:  # the client went away (a late commit's)
            self.close_connection = True

    def send_response(self, code, message=None):
        self.log_request(code)
        self.send_response_only(code, message)
        self.send_header("Server", self.version_string())
        if not ctl["no_date"]:
            self.send_header("Date", self.date_time_string())

    def date_time_string(self, timestamp=None):
        return super().date_time_string(time.time() + ctl["date_offset"])

    def log_message(self, *a):
        pass


class Server(http.server.ThreadingHTTPServer):
    def server_bind(self):
        # A small receive buffer (taken by every accepted connection), so a slow
        # upload_rate is a slow uplink: what the client has not sent yet stays in
        # its own buffer, and a reset from it discards that.
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
        super().server_bind()


Server(("127.0.0.1", port), H).serve_forever()
