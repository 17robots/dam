#!/usr/bin/env python3
"""Stateful mock of the EC2 / SSM / IAM calls dam-provider-aws makes for VPCs,
subnets, security groups (rules kept as AWS keeps them), instances, AMI lookups
by name and IAM roles, for scripts/smoke_aws.sh.

Usage: mock_ec2.py PORT

  GET  /_log       JSON list of every call: {"action": ..., "params": {...}}
  POST /_log       forget the log
  GET  /_sg/<id>   JSON {"ingress": [...], "egress": [...]} as "proto|from|to|kind|value"
  POST /_sg/<id>   add a rule out of band: body {"dir": "ingress", "rule": "tcp|22|22|cidr|1.2.3.4/32"}
  POST /_fail      {"action": "AuthorizeSecurityGroupEgress"}: that action answers 400 once
SSM: POST / with X-Amz-Target AmazonSSM.GetParameter (JSON body {"Name": ...}).
"""
import http.server
import json
import sys
import urllib.parse

port = int(sys.argv[1])
log = []
vpcs = {}
subnets = {}
groups = {}  # id -> {"vpc": str, "name": str, "ingress": set, "egress": set}
instances = {}
roles = {}
fail_once = set()
counter = [0]
SSM = {
    "/aws/service/ubuntu/ami-id": {"Type": "String", "Value": "ami-ssm123", "Version": 4, "DataType": "aws:ec2:image"},
    "/app/db-password": {"Type": "SecureString", "Value": "AQICAHsecret", "Version": 1, "DataType": "text"},
}


def new_id(prefix):
    counter[0] += 1
    return "%s-%04d" % (prefix, counter[0])


def error(code, message, status=400):
    body = "<Response><Errors><Error><Code>%s</Code><Message>%s</Message></Error></Errors></Response>" % (code, message)
    return status, body


def perms(params):
    """IpPermissions.N.* into a set of canonical one-source rules."""
    out = set()
    n = 1
    while ("IpPermissions.%d.IpProtocol" % n) in params:
        pre = "IpPermissions.%d." % n
        proto = params[pre + "IpProtocol"]
        frm = params.get(pre + "FromPort", "")
        to = params.get(pre + "ToPort", "")
        if proto == "-1":
            frm = to = ""
        found = False
        for key, kind, field in (("IpRanges", "cidr", "CidrIp"), ("Ipv6Ranges", "cidr6", "CidrIpv6"),
                                 ("Groups", "group", "GroupId"), ("PrefixListIds", "prefix", "PrefixListId")):
            m = 1
            while ("%s%s.%d.%s" % (pre, key, m, field)) in params:
                out.add("%s|%s|%s|%s|%s" % (proto, frm, to, kind, params["%s%s.%d.%s" % (pre, key, m, field)]))
                found = True
                m += 1
        if not found:
            raise ValueError("permission %d has no source" % n)
        n += 1
    return out


def perm_xml(rules):
    items = []
    for r in sorted(rules):
        proto, frm, to, kind, value = r.split("|")
        x = "<item><ipProtocol>%s</ipProtocol>" % proto
        if frm != "":
            x += "<fromPort>%s</fromPort><toPort>%s</toPort>" % (frm, to)
        lists = {"group": ("groups", "<item><userId>1</userId><groupId>%s</groupId></item>"),
                 "cidr": ("ipRanges", "<item><cidrIp>%s</cidrIp></item>"),
                 "cidr6": ("ipv6Ranges", "<item><cidrIpv6>%s</cidrIpv6></item>"),
                 "prefix": ("prefixListIds", "<item><prefixListId>%s</prefixListId></item>")}
        for k, (tag, tmpl) in lists.items():
            if kind == k:
                x += "<%s>%s</%s>" % (tag, tmpl % value, tag)
            else:
                x += "<%s/>" % tag
        items.append(x + "</item>")
    return "".join(items)


def sg_xml(gid):
    g = groups[gid]
    return ("<item><ownerId>1</ownerId><groupId>%s</groupId><groupName>%s</groupName><vpcId>%s</vpcId>"
            "<ipPermissions>%s</ipPermissions><ipPermissionsEgress>%s</ipPermissionsEgress></item>"
            % (gid, g["name"], g["vpc"], perm_xml(g["ingress"]), perm_xml(g["egress"])))


def new_group(vpc, name):
    gid = new_id("sg")
    groups[gid] = {"vpc": vpc, "name": name, "ingress": set(), "egress": {"-1|||cidr|0.0.0.0/0"}}
    return gid


def ec2(action, p):
    if action == "CreateVpc":
        vid = new_id("vpc")
        v6 = "2600:1f18:aaaa:bb00::/56" if p.get("AmazonProvidedIpv6CidrBlock") == "true" else ""
        vpcs[vid] = {"cidr": p["CidrBlock"], "v6": v6}
        dg = new_group(vid, "default")
        groups[dg]["ingress"].add("-1|||group|%s" % dg)
        return 200, "<CreateVpcResponse><vpc><vpcId>%s</vpcId><cidrBlock>%s</cidrBlock></vpc></CreateVpcResponse>" % (vid, p["CidrBlock"])
    if action == "DescribeVpcs":
        vid = p.get("VpcId.1", "")
        if vid not in vpcs:
            return error("InvalidVpcID.NotFound", "no vpc")
        v = vpcs[vid]
        assoc = "<ipv6CidrBlockAssociationSet><item><ipv6CidrBlock>%s</ipv6CidrBlock></item></ipv6CidrBlockAssociationSet>" % v["v6"] if v["v6"] else ""
        return 200, "<DescribeVpcsResponse><vpcSet><item><vpcId>%s</vpcId><cidrBlock>%s</cidrBlock>%s</item></vpcSet></DescribeVpcsResponse>" % (vid, v["cidr"], assoc)
    if action == "DeleteVpc":
        vpcs.pop(p["VpcId"], None)
        return 200, "<DeleteVpcResponse><return>true</return></DeleteVpcResponse>"
    if action in ("ModifyVpcAttribute", "ModifySubnetAttribute", "CreateTags", "ModifyInstanceAttribute", "ModifyInstanceMetadataOptions"):
        return 200, "<%sResponse><return>true</return></%sResponse>" % (action, action)
    if action == "CreateSubnet":
        sid = new_id("subnet")
        subnets[sid] = {"vpc": p["VpcId"], "cidr": p["CidrBlock"]}
        return 200, "<CreateSubnetResponse><subnet><subnetId>%s</subnetId><vpcId>%s</vpcId></subnet></CreateSubnetResponse>" % (sid, p["VpcId"])
    if action == "DescribeSubnets":
        sid = p.get("SubnetId.1", "")
        if sid not in subnets:
            return error("InvalidSubnetID.NotFound", "no subnet")
        return 200, "<DescribeSubnetsResponse><subnetSet><item><subnetId>%s</subnetId><vpcId>%s</vpcId><cidrBlock>%s</cidrBlock></item></subnetSet></DescribeSubnetsResponse>" % (sid, subnets[sid]["vpc"], subnets[sid]["cidr"])
    if action == "DeleteSubnet":
        subnets.pop(p["SubnetId"], None)
        return 200, "<DeleteSubnetResponse><return>true</return></DeleteSubnetResponse>"
    if action == "CreateSecurityGroup":
        gid = new_group(p.get("VpcId", ""), p["GroupName"])
        return 200, "<CreateSecurityGroupResponse><return>true</return><groupId>%s</groupId></CreateSecurityGroupResponse>" % gid
    if action == "DescribeSecurityGroups":
        if "GroupId.1" in p:
            ids = [p["GroupId.1"]] if p["GroupId.1"] in groups else []
            if not ids:
                return error("InvalidGroup.NotFound", "no group")
        else:
            ids = [g for g in sorted(groups) if
                   (p.get("Filter.1.Name") != "vpc-id" or groups[g]["vpc"] == p.get("Filter.1.Value.1")) and
                   (p.get("Filter.2.Name") != "group-name" or groups[g]["name"] == p.get("Filter.2.Value.1"))]
        return 200, "<DescribeSecurityGroupsResponse><securityGroupInfo>%s</securityGroupInfo></DescribeSecurityGroupsResponse>" % "".join(sg_xml(g) for g in ids)
    if action == "DeleteSecurityGroup":
        groups.pop(p["GroupId"], None)
        return 200, "<DeleteSecurityGroupResponse><return>true</return></DeleteSecurityGroupResponse>"
    if action.startswith("AuthorizeSecurityGroup") or action.startswith("RevokeSecurityGroup"):
        gid = p["GroupId"]
        if gid not in groups:
            return error("InvalidGroup.NotFound", "no group")
        side = "ingress" if action.endswith("Ingress") else "egress"
        try:
            rules = perms(p)
        except ValueError as e:
            return error("MissingParameter", str(e))
        have = groups[gid][side]
        if action.startswith("Authorize"):
            if rules & have:
                return error("InvalidPermission.Duplicate", "duplicate")
            have |= rules
        else:
            if not rules <= have:
                return error("InvalidPermission.NotFound", "not found")
            have -= rules
        return 200, "<%sResponse><return>true</return></%sResponse>" % (action, action)
    if action == "DescribeImages" and p.get("Filter.1.Name") == "name":
        return 200, "<DescribeImagesResponse><imagesSet><item><imageId>ami-ubuntu-2404</imageId><name>%s</name></item></imagesSet></DescribeImagesResponse>" % p.get("Filter.1.Value.1", "")
    if action == "DescribeImages":
        return 200, "<DescribeImagesResponse><imagesSet><item><imageId>%s</imageId><name>img</name><rootDeviceName>/dev/sda1</rootDeviceName></item></imagesSet></DescribeImagesResponse>" % p.get("ImageId.1", "ami-x")
    if action == "RunInstances":
        iid = new_id("i")
        instances[iid] = {"state": "running"}
        return 200, "<RunInstancesResponse><instancesSet><item><instanceId>%s</instanceId><privateIpAddress>10.0.1.%d</privateIpAddress></item></instancesSet></RunInstancesResponse>" % (iid, counter[0])
    if action == "DescribeInstances":
        iid = p.get("InstanceId.1", "")
        if iid not in instances:
            return error("InvalidInstanceID.NotFound", "no instance")
        return 200, "<DescribeInstancesResponse><reservationSet><item><instancesSet><item><instanceId>%s</instanceId><instanceState><name>%s</name></instanceState><privateIpAddress>10.0.1.7</privateIpAddress><ipAddress>203.0.113.7</ipAddress></item></instancesSet></item></reservationSet></DescribeInstancesResponse>" % (iid, instances[iid]["state"])
    if action == "TerminateInstances":
        instances.pop(p["InstanceId.1"], None)
        return 200, "<TerminateInstancesResponse/>"
    if action in ("CreateRole", "GetRole"):
        name = p.get("RoleName", "")
        if action == "CreateRole":
            roles[name] = "arn:aws:iam::123456789012:role/" + name
        if name not in roles:
            return error("NoSuchEntity", "no role " + name, 404)
        return 200, "<%sResponse><%sResult><Role><RoleName>%s</RoleName><Arn>%s</Arn></Role></%sResult></%sResponse>" % (action, action, name, roles[name], action, action)
    if action == "DeleteRole":
        roles.pop(p.get("RoleName", ""), None)
        return 200, "<DeleteRoleResponse/>"
    return error("InvalidAction", "mock_ec2 does not know %s" % action)


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _reply(self, status, body, ctype="text/xml"):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/_log":
            return self._reply(200, json.dumps(log), "application/json")
        if self.path.startswith("/_sg/"):
            g = groups.get(self.path[5:])
            if g is None:
                return self._reply(404, "{}", "application/json")
            return self._reply(200, json.dumps({"ingress": sorted(g["ingress"]), "egress": sorted(g["egress"])}), "application/json")
        self._reply(404, "")

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode()
        if self.path == "/_log":
            log.clear()
            return self._reply(200, "{}", "application/json")
        if self.path == "/_fail":
            fail_once.add(json.loads(body)["action"])
            return self._reply(200, "{}", "application/json")
        if self.path.startswith("/_sg/"):
            req = json.loads(body)
            groups[self.path[5:]][req["dir"]].add(req["rule"])
            return self._reply(200, "{}", "application/json")
        target = self.headers.get("X-Amz-Target", "")
        if target == "AmazonSSM.GetParameter":
            name = json.loads(body)["Name"]
            log.append({"action": "GetParameter", "params": {"Name": name}})
            if name not in SSM:
                return self._reply(400, json.dumps({"__type": "ParameterNotFound", "message": name}), "application/x-amz-json-1.1")
            p = dict(SSM[name], Name=name, ARN="arn:aws:ssm:us-east-1:1:parameter" + name)
            return self._reply(200, json.dumps({"Parameter": p}), "application/x-amz-json-1.1")
        params = dict(urllib.parse.parse_qsl(body, keep_blank_values=True))
        action = params.get("Action", "")
        log.append({"action": action, "params": params})
        if action in fail_once:
            fail_once.discard(action)
            status, out = error("UnauthorizedOperation", "mock failure for " + action, 403)
        else:
            status, out = ec2(action, params)
        self._reply(status, out)


http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
