#!/usr/bin/env bash
set -euo pipefail

DAM="${1:-./build/dam}"
AWS_PROV="${2:-./build/dam-provider-aws}"
DAM="$(cd "$(dirname "$DAM")" && pwd)/$(basename "$DAM")"
AWS_PROV="$(cd "$(dirname "$AWS_PROV")" && pwd)/$(basename "$AWS_PROV")"
TMP="$(mktemp -d /tmp/dam-v08-smoke.XXXXXX)"
MOCK_PID=""

cleanup() {
  if [[ -n "${MOCK_PID:-}" ]]; then kill "$MOCK_PID" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "==> [1/5] Starting live mock S3 + AWS (VPC/Subnet/SG/IAM/AMI) server on 127.0.0.1:19822"
python3 - "$TMP/mock.log" <<'PY' &
import sys
from http.server import HTTPServer, BaseHTTPRequestHandler
log = open(sys.argv[1], "w", buffering=1)
store = {}

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        log.write(f"GET {self.path}\n")
        if self.path in store:
            self.send_response(200); self.end_headers()
            self.wfile.write(store[self.path])
        else:
            self.send_response(404); self.end_headers()
    def do_PUT(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        auth = self.headers.get("Authorization", "")
        log.write(f"PUT {self.path} len={len(body)} auth={auth[:16]}\n")
        store[self.path] = body
        self.send_response(200); self.end_headers()
    def do_DELETE(self):
        log.write(f"DELETE {self.path}\n")
        store.pop(self.path, None)
        self.send_response(204); self.end_headers()
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8", "replace")
        log.write(f"POST {self.path} body={body[:80]}\n")
        if "Action=CreateVpc" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<CreateVpcResponse><vpc><vpcId>vpc-12345</vpcId><cidrBlock>10.0.0.0/16</cidrBlock></vpc></CreateVpcResponse>")
        elif "Action=DescribeVpcs" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<DescribeVpcsResponse><vpcSet><item><vpcId>vpc-12345</vpcId><cidrBlock>10.0.0.0/16</cidrBlock></item></vpcSet></DescribeVpcsResponse>")
        elif "Action=CreateSubnet" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<CreateSubnetResponse><subnet><subnetId>subnet-abc</subnetId><vpcId>vpc-12345</vpcId><cidrBlock>10.0.1.0/24</cidrBlock></subnet></CreateSubnetResponse>")
        elif "Action=DescribeSubnets" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<DescribeSubnetsResponse><subnetSet><item><subnetId>subnet-abc</subnetId><vpcId>vpc-12345</vpcId><cidrBlock>10.0.1.0/24</cidrBlock></item></subnetSet></DescribeSubnetsResponse>")
        elif "Action=CreateSecurityGroup" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<CreateSecurityGroupResponse><groupId>sg-999</groupId></CreateSecurityGroupResponse>")
        elif "Action=DescribeSecurityGroups" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<DescribeSecurityGroupsResponse><securityGroupInfo><item><groupId>sg-999</groupId></item></securityGroupInfo></DescribeSecurityGroupsResponse>")
        elif "Action=CreateRole" in body or "Action=GetRole" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<CreateRoleResponse><Role><Arn>arn:aws:iam::123456789012:role/app-role</Arn></Role></CreateRoleResponse>")
        elif "Action=DescribeImages" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<DescribeImagesResponse><imagesSet><item><imageId>ami-ubuntu-2404</imageId><name>ubuntu-24.04</name></item></imagesSet></DescribeImagesResponse>")
        else:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<Ok/>")

HTTPServer(("127.0.0.1", 19822), H).serve_forever()
PY
MOCK_PID=$!
# Wait until the mock accepts connections (a fixed sleep raced on slow macOS runners).
i=0
until curl -s -o /dev/null http://127.0.0.1:19822/; do
  i=$((i + 1))
  if [ "$i" -ge 100 ]; then echo "mock S3 did not start" >&2; exit 1; fi
  sleep 0.1
done

echo "==> [2/5] Testing saved plan (--out plan.json -> apply plan.json) + stale plan rejection + workspaces"
cd "$TMP"
"$DAM" workspace new staging | grep "switched to workspace 'staging'" >/dev/null
"$DAM" workspace show | grep "staging" >/dev/null
"$DAM" workspace list | grep "\* staging" >/dev/null

cat > "$TMP/stack.dcf" <<EOF
name = v08-demo
inputs {
  n = 2
}
data {
  tag {
    kind = local.exec
    cmd = "echo release-42"
  }
}
resources {
  dir {
    kind = local.dir
    path = "$TMP/out"
  }
  node {
    kind = local.file
    count = "\${input.n}"
    depends_on = dir
    path = "$TMP/out/node-\${each.index}.txt"
    content = "node=\${each.index};tag=\${data.tag.stdout}"
  }
}
EOF

"$DAM" plan "$TMP/stack.dcf" --out "$TMP/plan.json"
"$DAM" apply "$TMP/plan.json"
grep -q "node=0;tag=release-42" "$TMP/out/node-0.txt"
grep -q "node=1;tag=release-42" "$TMP/out/node-1.txt"

# Re-applying the SAME saved plan after state mutated must abort cleanly!
if "$DAM" apply "$TMP/plan.json" 2>"$TMP/stale.err"; then
  echo "FAIL: stale plan was not rejected!" >&2
  exit 1
fi
grep -q "stale plan file" "$TMP/stale.err"
echo "PASS: Saved plan + stale drift rejection + count + data + workspaces verified"

echo "==> [3/5] Testing declarative 'moved' block (zero destroy/recreate)"
cat > "$TMP/stack_moved.dcf" <<EOF
name = v08-demo
inputs { n = 2 }
moved = [
  { from = "dir", to = "root_dir" }
]
data {
  tag {
    kind = local.exec
    cmd = "echo release-42"
  }
}
resources {
  root_dir {
    kind = local.dir
    path = "$TMP/out"
  }
  node {
    kind = local.file
    count = "\${input.n}"
    depends_on = root_dir
    path = "$TMP/out/node-\${each.index}.txt"
    content = "node=\${each.index};tag=\${data.tag.stdout}"
  }
}
EOF
"$DAM" plan "$TMP/stack_moved.dcf" | grep "1 move" >/dev/null
"$DAM" apply "$TMP/stack_moved.dcf" | grep "created 0, updated 0, destroyed 0" >/dev/null
"$DAM" state list | grep "root_dir" >/dev/null
echo "PASS: Declarative moved block migrated state with zero destroy/recreate"

echo "==> [4/5] Testing S3-compatible remote state backend (SigV4 lock + pull + push)"
cat > "$TMP/s3_stack.dcf" <<EOF
name = s3-state-demo
state {
  driver = s3
  bucket = my-dam-state
  key = prod/state.db
  region = us-east-1
  endpoint = "http://127.0.0.1:19822"
}
resources {
  f {
    kind = local.file
    path = "$TMP/s3-file.txt"
    content = "s3-backed"
  }
}
EOF
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" apply "$TMP/s3_stack.dcf"
grep -q "PUT /my-dam-state/workspaces/staging/prod/state.db" "$TMP/mock.log"
grep -q "DELETE /my-dam-state/workspaces/staging/prod/state.db.lock" "$TMP/mock.log"
# Delete local cache and verify dam pulls remote state cleanly from S3 (0 changes!)
rm -f "$TMP/.dam/workspaces/staging/state.db" "$TMP/.dam/s3-cache.db"
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" plan "$TMP/s3_stack.dcf" --detailed-exitcode
echo "PASS: S3 remote state pull/lock/push verified with AWS SigV4"

echo "==> [5/5] Testing AWS VPC + Subnet + Security Group + IAM Role + data aws.ami"
cat > "$TMP/aws_core.dcf" <<EOF
name = aws-core-demo
providers {
  aws = "$AWS_PROV"
}
data {
  ubuntu {
    kind = aws.ami
    name_filter = "ubuntu-24.04"
    endpoint = "http://127.0.0.1:19822"
  }
}
resources {
  vpc {
    kind = aws.vpc
    cidr_block = "10.0.0.0/16"
    endpoint = "http://127.0.0.1:19822"
  }
  subnet {
    kind = aws.subnet
    vpc_id = "\${ref.vpc.vpc_id}"
    cidr_block = "10.0.1.0/24"
    az = "us-east-1a"
    endpoint = "http://127.0.0.1:19822"
  }
  sg {
    kind = aws.security_group
    name = "app-sg"
    vpc_id = "\${ref.vpc.vpc_id}"
    endpoint = "http://127.0.0.1:19822"
  }
  role {
    kind = aws.iam_role
    name = "app-role"
    endpoint = "http://127.0.0.1:19822"
  }
}
outputs {
  ami_id = "\${data.ubuntu.image_id}"
  vpc_id = "\${ref.vpc.vpc_id}"
  subnet_id = "\${ref.subnet.subnet_id}"
  sg_id = "\${ref.sg.group_id}"
  role_arn = "\${ref.role.arn}"
}
EOF
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" apply "$TMP/aws_core.dcf" --state "$TMP/aws.db"
OUTS="$("$DAM" output --dcf --state "$TMP/aws.db")"
echo "$OUTS"
echo "$OUTS" | grep 'ami_id = .*ami-ubuntu-2404' >/dev/null
echo "$OUTS" | grep 'vpc_id = .*vpc-12345' >/dev/null
echo "$OUTS" | grep 'subnet_id = .*subnet-abc' >/dev/null
echo "$OUTS" | grep 'sg_id = .*sg-999' >/dev/null
echo "$OUTS" | grep 'role_arn = .*arn:aws:iam::123456789012:role/app-role' >/dev/null
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" destroy "$TMP/aws_core.dcf" --state "$TMP/aws.db"
echo "PASS: AWS VPC + Subnet + Security Group + IAM Role + data aws.ami verified!"
echo ""
echo "DAM V0.8.0 FULL SUITE PASSED!"
