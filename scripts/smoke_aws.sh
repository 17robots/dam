#!/usr/bin/env bash
# End-to-end smoke of dam-provider-aws's EC2 networking against a stateful mock
# EC2 / SSM API (tests/mock_ec2.py): a VPC and subnet with IPv6, the VPC's
# default security group adopted and stripped, a bastion group, a web group
# whose ingress names the bastion group, an instance launched from an AMI id
# looked up in SSM.
#
#   1. apply: the instance gets its security groups, IMDSv2-only metadata, an
#      encrypted root volume and a public IP; declared egress replaces AWS's
#      allow-all rule (undeclared egress is left alone); the default group
#      loses its rules; re-plan is clean. Its user_data is a cloud-config
#      sent `compress = gzip` (UserData is base64 of the gzip); a change diffs
#      as text, and the same text uncompressed is over EC2's 16 KB, refused at
#      plan time
#   2. a rule added out of band is drift, and apply revokes it
#   3. security_group_ids and metadata_options change in place; root_volume
#      replaces the instance
#   4. a rule with no source, a bad metadata option and a SecureString lookup
#      are errors before anything is created
#   5. a group whose rules cannot be applied is removed again (no orphan)
#   6. destroy deletes everything but the default group, which is only forgotten
#   7. a plugin given as a binary path (`providers { aws = "/path/dam-provider-aws" }`)
#      is started by dam with the AWS_* credentials: an IAM role, a VPC and an AMI looked
#      up by name (data aws.ami) apply, their outputs reach `dam output`, and destroy runs
#
# Usage: scripts/smoke_aws.sh [path/to/dam]
#   dam-provider-aws is taken from the dam binary's directory. Needs python3 and curl.
set -euo pipefail

. "$(dirname "$0")/lib/common.sh"
smoke_init aws "${1:-}"
[[ -x "$BIN_DIR/dam-provider-aws" ]] || fail "missing $BIN_DIR/dam-provider-aws (build plugins/aws next to dam)"
start_mock P_API ec2
API="http://127.0.0.1:$P_API"
P_PLUGIN="$(free_port)"
AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST start "$BIN_DIR/dam-provider-aws" --port "$P_PLUGIN"
wait_port "$P_PLUGIN" health

export NO_COLOR=1
mkdir -p "$TMP/work"
cd "$TMP/work"

# py EXPR: evaluates EXPR with `log` bound to the mock's call log and
# `sg(id)` to a group's rules.
py() {
  curl -sS "$API/_log" | python3 -c "
import json, sys, urllib.request
log = json.load(sys.stdin)
def sg(g):
    return json.load(urllib.request.urlopen('$API/_sg/' + g))
def calls(a):
    return [c['params'] for c in log if c['action'] == a]
print($1)"
}
clear_log() { curl -sS -X POST "$API/_log" >/dev/null; }

APP_SGS='["${ref.web.group_id}"]'
HOP=2
ROOT_GB=20
write_stack() {
  cat >stack.dcf <<EOF
name = aws-smoke
providers {
  aws = "http://127.0.0.1:$P_PLUGIN"
}
data {
  ubuntu { kind = aws.ssm_parameter, name = "/aws/service/ubuntu/ami-id", endpoint = "$API" }
}
resources {
  vpc {
    kind = aws.vpc
    name = main
    cidr_block = "10.0.0.0/16"
    amazon_provided_ipv6 = true
    enable_dns_hostnames = true
    endpoint = "$API"
  }
  subnet {
    kind = aws.subnet
    vpc_id = "\${ref.vpc.vpc_id}"
    cidr_block = "10.0.1.0/24"
    ipv6_cidr_block = "2600:1f18:aaaa:bb01::/64"
    assign_ipv6_address_on_creation = true
    map_public_ip_on_launch = true
    availability_zone = "us-east-1a"
    endpoint = "$API"
  }
  default_sg {
    kind = aws.default_security_group
    vpc_id = "\${ref.vpc.vpc_id}"
    endpoint = "$API"
  }
  bastion {
    kind = aws.security_group
    name = bastion
    vpc_id = "\${ref.vpc.vpc_id}"
    ingress = [{ port = 22, cidr = "198.51.100.0/24" }]
    endpoint = "$API"
  }
  web {
    kind = aws.security_group
    name = web
    vpc_id = "\${ref.vpc.vpc_id}"
    ingress = [
      { port = 443, cidr_blocks = ["0.0.0.0/0", "::/0"] },
      { port = 22, source_security_group_id = "\${ref.bastion.group_id}" },
    ]
    egress = [{ port = 443, cidr = "0.0.0.0/0" }]
    endpoint = "$API"
  }
  app {
    kind = aws.ec2_instance
    name = app
    ami = "\${data.ubuntu.value}"
    subnet_id = "\${ref.subnet.subnet_id}"
    security_group_ids = $APP_SGS
    associate_public_ip = true
    metadata_options { http_put_response_hop_limit = $HOP }
    root_volume { size_gb = $ROOT_GB, type = gp3 }
    user_data {
      cloud_config { runcmd = [[echo, "launched by dam"]], write_files = [{ path = /etc/motd, content = "$MOTD" }] }
      compress = gzip
    }
    endpoint = "$API"
  }
}
outputs {
  app_private_ip = "\${ref.app.private_ip}"
}
EOF
}

plan() { "$DAM" plan stack.dcf 2>&1; }
apply() { "$DAM" apply --yes stack.dcf 2>&1; }
summary() { grep -E '^Plan:' <<<"$1" | tail -1; }
expect_summary() {
  local out="$1" want="$2" what="$3"
  grep -F -- "$want" >/dev/null <<<"$(summary "$out")" || { echo "$out" >&2; fail "$what: expected '$want', got '$(summary "$out")'"; }
}
idempotent() {
  local out
  out="$(plan)" || { echo "$out" >&2; fail "$1: re-plan failed"; }
  expect_summary "$out" "0 create, 0 update, 0 drift, 0 destroy" "$1: re-plan"
}
must_apply() {
  local out
  out="$(apply)" || { echo "$out" >&2; fail "$1: apply failed"; }
}

echo "==> 1. apply: groups, IMDSv2, encrypted root volume, egress replaced, default group stripped"
# A cloud-config of about 27 KB of repeated lines: over EC2's 16 KB as text, a few
# hundred bytes as gzip (compress = gzip), which the plugin declares binary.
MOTD="$(for i in $(seq 1 1000); do printf 'welcome to the dam smoke %s\\n' $((i % 7)); done)"
write_stack
must_apply "first apply"
WEB="$(py '[c["params"]["GroupId"] for c in log if c["action"]=="AuthorizeSecurityGroupEgress"][0]')"
BASTION="$(py '[c["params"]["GroupId"] for c in log if c["action"]=="AuthorizeSecurityGroupIngress" and c["params"].get("IpPermissions.1.IpRanges.1.CidrIp")=="198.51.100.0/24"][0]')"
DEFAULT="$(py '[c["params"]["GroupId"] for c in log if c["action"]=="RevokeSecurityGroupEgress" and c["params"]["GroupId"] != "'"$WEB"'"][0]')"
[[ "$(py "sg('$WEB')")" == "{'ingress': ['tcp|22|22|group|$BASTION', 'tcp|443|443|cidr6|::/0', 'tcp|443|443|cidr|0.0.0.0/0'], 'egress': ['tcp|443|443|cidr|0.0.0.0/0']}" ]] \
  || fail "web group rules: $(py "sg('$WEB')")"
[[ "$(py "sg('$BASTION')['egress']")" == "['-1|||cidr|0.0.0.0/0']" ]] || fail "undeclared egress was touched: $(py "sg('$BASTION')")"
[[ "$(py "sg('$DEFAULT')")" == "{'ingress': [], 'egress': []}" ]] || fail "default group not stripped: $(py "sg('$DEFAULT')")"
run="$(py 'calls("RunInstances")[0]')"
for want in "'ImageId': 'ami-ssm123'" "'NetworkInterface.1.SecurityGroupId.1': '$WEB'" "'NetworkInterface.1.AssociatePublicIpAddress': 'true'" \
  "'MetadataOptions.HttpTokens': 'required'" "'MetadataOptions.HttpPutResponseHopLimit': '2'" "'BlockDeviceMapping.1.DeviceName': '/dev/sda1'" \
  "'BlockDeviceMapping.1.Ebs.Encrypted': 'true'" "'BlockDeviceMapping.1.Ebs.VolumeSize': '20'" "'BlockDeviceMapping.1.Ebs.VolumeType': 'gp3'"; do
  grep -F -- "$want" >/dev/null <<<"$run" || fail "RunInstances lacks $want: $run"
done
grep -F "'SubnetId'" >/dev/null <<<"$run" && fail "RunInstances sent SubnetId next to a network interface: $run"
# UserData is base64 of a gzip member (no name, mtime 0) holding the cloud-config.
ud="$(py '" ".join(map(str, (lambda z: (lambda t: (z[:4].hex(), z[4:8].hex(), len(z), len(t), t.startswith("#cloud-config\n"), "launched by dam" in t, t.count("welcome to the dam smoke")))(__import__("gzip").decompress(z).decode()))(__import__("base64").b64decode(calls("RunInstances")[0]["UserData"]))))')"
read -r ud_magic ud_mtime ud_gz ud_text ud_head ud_cmd ud_lines <<<"$ud"
[[ "$ud_magic" == 1f8b0800 && "$ud_mtime" == 00000000 && "$ud_head" == True && "$ud_cmd" == True && "$ud_lines" == 1000 ]] || fail "UserData is not the gzip of the cloud-config: $ud"
(( ud_text > 16384 && ud_gz < 16384 )) || fail "expected text over 16 KB and gzip under it: $ud"
[[ "$(py 'calls("CreateVpc")[0].get("AmazonProvidedIpv6CidrBlock")')" == true ]] || fail "VPC without IPv6"
[[ "$(py 'calls("ModifyVpcAttribute")[0].get("EnableDnsHostnames.Value")')" == true ]] || fail "DNS hostnames not enabled"
[[ "$(py 'calls("CreateTags")[0]')" == *"'Tag.1.Value': 'main'"* ]] || fail "VPC Name tag not applied: $(py 'calls("CreateTags")')"
[[ "$(py 'calls("CreateSubnet")[0].get("Ipv6CidrBlock")')" == "2600:1f18:aaaa:bb01::/64" ]] || fail "subnet without IPv6 block"
[[ "$(py 'sorted(k for c in calls("ModifySubnetAttribute") for k in c if k.endswith(".Value"))')" == "['AssignIpv6AddressOnCreation.Value', 'MapPublicIpOnLaunch.Value']" ]] || fail "subnet attributes"
"$DAM" output app_private_ip | grep -E '10\.0\.1\.' >/dev/null || fail "private_ip output"
idempotent "after the first apply"

# A change plans as a readable line diff of the text (state keeps the text,
# not the gzip), and replaces the instance.
sed 's/launched by dam/launched again/' stack.dcf >changed.dcf
out="$("$DAM" plan changed.dcf 2>&1)" || { echo "$out" >&2; fail "plan of a changed user_data"; }
grep -F -- '-/+ app: replace aws.ec2_instance (user_data forces replacement)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "user_data change is not a replacement"; }
{ grep -E -- '^ +- +- \[echo, launched by dam\]$' >/dev/null <<<"$out" && grep -E -- '^ +\+ +- \[echo, launched again\]$' >/dev/null <<<"$out"; } || { echo "$out" >&2; fail "the user_data diff is not readable text"; }
grep -F 'H4sI' >/dev/null <<<"$out" && fail "the plan shows gzip"
# Without compress, the same text is over EC2's 16 KB: refused at plan time
# (the plugin's GET /info limit), before anything is sent.
sed 's/      compress = gzip//' stack.dcf >big.dcf
out="$("$DAM" plan big.dcf 2>&1)" && { echo "$out" >&2; fail "plan accepted 16 KB+ user_data"; }
{ grep -F "resource 'app' (aws.ec2_instance): user_data is " >/dev/null <<<"$out" && grep -F "accepts at most 16384 bytes" >/dev/null <<<"$out"; } || { echo "$out" >&2; fail "the EC2 user_data limit error"; }

echo "==> 2. a rule added out of band is drift; apply revokes it"
curl -sS -X POST -d '{"dir": "ingress", "rule": "tcp|3389|3389|cidr|0.0.0.0/0"}' "$API/_sg/$WEB" >/dev/null
out="$(plan)" || { echo "$out" >&2; fail "plan after an out-of-band rule"; }
expect_summary "$out" "1 drift" "out-of-band rule"
must_apply "drift repair"
[[ "$(py "sg('$WEB')['ingress']")" != *3389* ]] || fail "the out-of-band rule survived"
[[ "$(py "sg('$WEB')['ingress']")" == *"tcp|22|22|group|$BASTION"* ]] || fail "repair removed a declared rule"
idempotent "after the drift repair"

echo "==> 3. groups and metadata change in place; root_volume replaces"
APP_SGS='["${ref.web.group_id}", "${ref.bastion.group_id}"]'
HOP=3
write_stack
out="$(plan)" || { echo "$out" >&2; fail "plan after a groups change"; }
expect_summary "$out" "0 create, 1 update, 0 drift, 0 destroy" "groups change"
grep -E '~ app: update aws\.ec2_instance' >/dev/null <<<"$out" || { echo "$out" >&2; fail "the groups change is not an in-place update"; }
clear_log
must_apply "groups change"
[[ "$(py 'calls("ModifyInstanceAttribute")[0]')" == *"'GroupId.1': '$WEB', 'GroupId.2': '$BASTION'"* ]] || fail "ModifyInstanceAttribute: $(py 'calls("ModifyInstanceAttribute")')"
[[ "$(py 'calls("ModifyInstanceMetadataOptions")[0].get("HttpPutResponseHopLimit")')" == 3 ]] || fail "metadata not updated"
[[ "$(py 'len(calls("RunInstances")) + len(calls("TerminateInstances"))')" == 0 ]] || fail "an in-place change replaced the instance"
idempotent "after the groups change"
ROOT_GB=40
write_stack
out="$(plan)" || { echo "$out" >&2; fail "plan after a root volume change"; }
grep -F -- '-/+ app: replace aws.ec2_instance (root_volume forces replacement)' >/dev/null <<<"$out" || { echo "$out" >&2; fail "root_volume change is not a replacement"; }
ROOT_GB=20
write_stack

echo "==> 4. bad rules, bad metadata options and SecureString lookups are errors"
cat >bad.dcf <<EOF
name = aws-bad
providers {
  aws = "http://127.0.0.1:$P_PLUGIN"
}
resources {
  open { kind = aws.security_group, name = open, ingress = [{ port = 22 }], endpoint = "$API" }
}
EOF
clear_log
out="$("$DAM" apply --yes bad.dcf --state bad.db 2>&1)" && { echo "$out" >&2; fail "a rule with no source was applied"; }
grep -F 'ingress[0] names no source' >/dev/null <<<"$out" || { echo "$out" >&2; fail "no-source error"; }
[[ "$(py 'len(calls("CreateSecurityGroup"))')" == 0 ]] || fail "a group was created for a rejected rule"
cat >vm.dcf <<EOF
name = aws-bad-vm
providers {
  aws = "http://127.0.0.1:$P_PLUGIN"
}
resources {
  vm { kind = aws.ec2_instance, ami = ami-1, metadata_options { http_tokens = sometimes }, endpoint = "$API" }
}
EOF
out="$("$DAM" apply --yes vm.dcf --state vm.db 2>&1)" && { echo "$out" >&2; fail "a bad metadata option was applied"; }
grep -F 'metadata_options.http_tokens: expected one of "required", "optional"' >/dev/null <<<"$out" || { echo "$out" >&2; fail "schema error for http_tokens"; }
# A value the schema allows but AWS does not is the plugin's error.
sed -i.bak 's/http_tokens = sometimes/http_put_response_hop_limit = 99/' vm.dcf
out="$("$DAM" apply --yes vm.dcf --state vm.db 2>&1)" && { echo "$out" >&2; fail "a bad hop limit was applied"; }
grep -F "metadata_options.http_put_response_hop_limit '99' must be 1-64" >/dev/null <<<"$out" || { echo "$out" >&2; fail "hop limit error"; }
[[ "$(py 'len(calls("RunInstances"))')" == 0 ]] || fail "an instance was launched with a bad metadata option"
cat >secret.dcf <<EOF
name = aws-secret
providers {
  aws = "http://127.0.0.1:$P_PLUGIN"
}
data {
  pw { kind = aws.ssm_parameter, name = "/app/db-password", endpoint = "$API" }
}
resources {
  f { kind = local.file, path = "./pw.txt", content = "\${data.pw.value}" }
}
EOF
out="$("$DAM" plan secret.dcf --state secret.db 2>&1)" && { echo "$out" >&2; fail "a SecureString was read"; }
grep -F 'is a SecureString' >/dev/null <<<"$out" || { echo "$out" >&2; fail "SecureString error"; }
grep -F 'AQICAHsecret' >/dev/null <<<"$out" && fail "the SecureString value was printed"

echo "==> 5. a group whose rules cannot be applied is removed again"
cat >half.dcf <<EOF
name = aws-half
providers {
  aws = "http://127.0.0.1:$P_PLUGIN"
}
resources {
  locked { kind = aws.security_group, name = locked, egress = [], endpoint = "$API" }
}
EOF
clear_log
curl -sS -X POST -d '{"action": "RevokeSecurityGroupEgress"}' "$API/_fail" >/dev/null
out="$("$DAM" apply --yes half.dcf --state half.db 2>&1)" && { echo "$out" >&2; fail "a half-configured group was recorded"; }
grep -F 'removed it again' >/dev/null <<<"$out" || { echo "$out" >&2; fail "rollback message"; }
LOCKED="$(py '[c["params"]["GroupId"] for c in log if c["action"]=="RevokeSecurityGroupEgress"][0]')"
[[ "$(py "[c['GroupId'] for c in calls('DeleteSecurityGroup')]")" == "['$LOCKED']" ]] || fail "the failed group was not deleted"
out="$("$DAM" apply half.dcf --state half.db 2>&1)" || { echo "$out" >&2; fail "retry after rollback"; }
[[ "$(py "sg([c['GroupId'] for c in calls('RevokeSecurityGroupEgress')][-1])['egress']")" == "[]" ]] || fail "egress = [] left rules behind"

echo "==> 6. destroy deletes everything but the default group, which is forgotten"
clear_log
out="$("$DAM" destroy --yes stack.dcf 2>&1)" || { echo "$out" >&2; fail "destroy"; }
[[ "$(py 'sorted(c["action"] for c in log if c["action"].startswith(("Delete", "Terminate")))')" == "['DeleteSecurityGroup', 'DeleteSecurityGroup', 'DeleteSubnet', 'DeleteVpc', 'TerminateInstances']" ]] \
  || fail "destroy calls: $(py 'sorted(c["action"] for c in log)')"
[[ "$(py "[c for c in log if '$DEFAULT' in json.dumps(c)]")" == "[]" ]] || fail "destroy touched the default group"

echo "==> 7. a plugin started from its binary path: IAM role, VPC, data aws.ami"
cat >core.dcf <<EOF
name = aws-core-demo
providers {
  aws = "$BIN_DIR/dam-provider-aws"
}
data {
  ubuntu {
    kind = aws.ami
    name_filter = "ubuntu-24.04"
    endpoint = "$API"
  }
}
resources {
  vpc {
    kind = aws.vpc
    cidr_block = "10.0.0.0/16"
    endpoint = "$API"
  }
  role {
    kind = aws.iam_role
    name = "app-role"
    endpoint = "$API"
  }
}
outputs {
  ami_id = "\${data.ubuntu.image_id}"
  vpc_id = "\${ref.vpc.vpc_id}"
  role_arn = "\${ref.role.arn}"
}
EOF
out="$(AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" apply --yes core.dcf --state core.db 2>&1)" || { echo "$out" >&2; fail "apply through a plugin binary path"; }
outs="$("$DAM" output --dcf --state core.db)"
for want in 'ami_id = .*ami-ubuntu-2404' 'vpc_id = .*vpc-[0-9]+' 'role_arn = .*arn:aws:iam::123456789012:role/app-role'; do
  grep -E "$want" >/dev/null <<<"$outs" || { echo "$outs" >&2; fail "outputs lack /$want/"; }
done
out="$(AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DAM" destroy --yes core.dcf --state core.db 2>&1)" || { echo "$out" >&2; fail "destroy through a plugin binary path"; }
[[ "$(py 'len(calls("DeleteRole"))')" == 1 ]] || fail "the IAM role was not deleted"

echo "PASS: smoke_aws (EC2 groups, metadata, root volume, IPv6, default group, SSM and AMI lookups, IAM roles)"
