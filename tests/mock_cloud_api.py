#!/usr/bin/env python3
"""Mock Cloudflare / AWS / GCP API with a switchable failure status, for
scripts/smoke_engine_fixes.sh (checks that provider plugins report API errors
as errors, and only a definite "not found" as a missing object).

Usage: mock_cloud_api.py PORT

Every request gets a canned success reply until switched:
  POST /_ctl {"status": N, "body": "..."}   answer HTTP N with that body (N = 0: back to success)
"""
import http.server
import json
import sys

port = int(sys.argv[1])
ctl = {"status": 0, "body": ""}

CF_OK = json.dumps({
    "success": True,
    "result": {"id": "rec-1", "name": "www.example.com", "type": "A", "content": "1.2.3.4"},
}).encode()
GCP_OK = json.dumps({"name": "net-1", "id": "123"}).encode()
AWS_OK = (b"<DescribeVpcsResponse><vpcSet><item><vpcId>vpc-1</vpcId>"
          b"<cidrBlock>10.0.0.0/16</cidrBlock></item></vpcSet></DescribeVpcsResponse>")


class H(http.server.BaseHTTPRequestHandler):
    def _handle(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.path == "/_ctl":
            ctl.update(json.loads(body or b"{}"))
            self._reply(200, b"{}")
            return
        if ctl["status"]:
            self._reply(ctl["status"], ctl["body"].encode())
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
