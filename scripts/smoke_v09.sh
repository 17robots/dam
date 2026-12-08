#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DAM="$ROOT/build/dam"
DCF_BIN="$(cd "$ROOT" && mise which dcf 2>/dev/null || command -v dcf)"

TMP="$(mktemp -d /tmp/dam-smoke-v09.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/home" "$TMP/bin" "$TMP/work"

# 1. Create a mock third-party provider plugin `dam-provider-acme` on PATH
cat > "$TMP/bin/dam-provider-acme" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--schema" ]]; then
  cat <<'SCHEMA'
type AcmeWidget = {
  /// Custom third-party Acme Widget resource.
  kind: "acme.widget"
  /// Widget size in units.
  size?: u32 | string min 1
  /// Widget color label.
  color?: string min 1
}
SCHEMA
  exit 0
fi
exit 1
EOF
chmod +x "$TMP/bin/dam-provider-acme"

echo "[1/5] Running dam schemas with custom dam-provider-acme on PATH..."
HOME="$TMP/home" PATH="$TMP/bin:$PATH" "$DAM" schemas | tee "$TMP/schemas.out"
grep -q "acme" "$TMP/schemas.out"
grep -q "AcmeWidget" "$TMP/home/.dam/schemas/resource.schema.dcf"
grep -q "resource_meta.schema.dcf" "$TMP/home/.dam/schemas/providers/acme.schema.dcf"

echo "[2/5] Checking built-in plugin --schema output..."
"$ROOT/build/dam-provider-aws" --schema | grep 'kind: "aws.vpc"' >/dev/null
"$ROOT/build/dam-provider-gcp" --schema | grep 'kind: "gcp.network"' >/dev/null
"$ROOT/build/dam-provider-cloudflare" --schema | grep 'kind: "cloudflare.r2_bucket"' >/dev/null
"$ROOT/build/dam-provider-podman" --schema | grep 'kind: "podman.container"' >/dev/null
"$ROOT/build/dam-provider-ssh" --schema | grep 'kind: "ssh.desk_agent"' >/dev/null
"$ROOT/build/dam-provider-draw" --schema | grep 'kind: "draw.image"' >/dev/null

echo "[3/5] Validating typed + third-party + fallback stacks with dcf check..."
cat > "$TMP/work/good.dcf" <<'EOF'
//@schema $dam/stack
name = typed-demo

resources {
  vpc {
    kind = "aws.vpc"
    cidr_block = "10.0.0.0/16"
    enable_dns_hostnames = true
  }
  widget {
    kind = "acme.widget"
    size = 42
    color = "cobalt"
    depends_on = vpc
  }
  mystery {
    kind = "unregistered.thing"
    arbitrary = 123
  }
}
EOF
HOME="$TMP/home" "$DCF_BIN" check "$TMP/work/good.dcf"

cat > "$TMP/work/bad_acme.dcf" <<'EOF'
//@schema $dam/stack
name = bad-acme
resources {
  widget {
    kind = "acme.widget"
    siz = 42
  }
}
EOF
if HOME="$TMP/home" "$DCF_BIN" check "$TMP/work/bad_acme.dcf" 2>/dev/null; then
  echo "FAIL: misspelled acme.widget field should have been rejected!" >&2
  exit 1
fi

echo "[4/5] Verifying live dcf lsp per-kind narrowing (built-in aws.vpc + dynamic acme.widget)..."
HOME="$TMP/home" DCF_BIN="$DCF_BIN" TMP_WORK="$TMP/work" python3 - <<'PY'
import json, os, subprocess
from pathlib import Path

dcf_bin = os.environ["DCF_BIN"]
work = Path(os.environ["TMP_WORK"])
stack_path = work / "lsp_demo.dcf"
stack_src = (
    '//@schema $dam/stack\n'
    'name = lsp-demo\n'
    'resources {\n'
    '  vpc {\n'
    '    kind = "aws.vpc"\n'
    '    \n'
    '  }\n'
    '  widget {\n'
    '    kind = "acme.widget"\n'
    '    \n'
    '  }\n'
    '}\n'
)
stack_path.write_text(stack_src, encoding="utf-8")
uri = stack_path.as_uri()

def send(p, obj):
    raw = json.dumps(obj).encode("utf-8")
    p.stdin.write(f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii") + raw)
    p.stdin.flush()

def recv(p):
    cl = 0
    while True:
        line = p.stdout.readline().decode("ascii")
        if line in ("\r\n", "\n", ""):
            break
        if line.lower().startswith("content-length:"):
            cl = int(line.split(":", 1)[1].strip())
    return json.loads(p.stdout.read(cl).decode("utf-8"))

proc = subprocess.Popen([dcf_bin, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    send(proc, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"capabilities": {}}})
    assert recv(proc)["id"] == 1
    send(proc, {"jsonrpc": "2.0", "method": "initialized", "params": {}})
    send(proc, {"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {
        "textDocument": {"uri": uri, "languageId": "dcf", "version": 1, "text": stack_src}
    }})
    _ = recv(proc)  # publishDiagnostics

    # vpc (line 5) -> aws.vpc fields ONLY
    send(proc, {"jsonrpc": "2.0", "id": 2, "method": "textDocument/completion", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 5, "character": 4}
    }})
    vpc_labels = {i["label"] for i in recv(proc)["result"]}
    assert "cidr_block" in vpc_labels and "enable_dns_hostnames" in vpc_labels, vpc_labels
    assert "size" not in vpc_labels and "ami" not in vpc_labels, vpc_labels

    # widget (line 9) -> dynamically discovered acme.widget fields + inherited meta fields ONLY
    send(proc, {"jsonrpc": "2.0", "id": 3, "method": "textDocument/completion", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 9, "character": 4}
    }})
    acme_labels = {i["label"] for i in recv(proc)["result"]}
    assert {"size", "color", "for_each", "depends_on"}.issubset(acme_labels), acme_labels
    assert "cidr_block" not in acme_labels and "ami" not in acme_labels, acme_labels

    # kind = (line 4, col 11) -> includes BOTH built-in aws.vpc AND dynamic acme.widget!
    send(proc, {"jsonrpc": "2.0", "id": 4, "method": "textDocument/completion", "params": {
        "textDocument": {"uri": uri}, "position": {"line": 4, "character": 11}
    }})
    kinds = {i["label"] for i in recv(proc)["result"]}
    assert {"aws.vpc", "aws.ec2_instance", "local.file", "acme.widget"}.issubset(kinds), kinds

    send(proc, {"jsonrpc": "2.0", "id": 5, "method": "shutdown", "params": None})
    assert recv(proc)["id"] == 5
    send(proc, {"jsonrpc": "2.0", "method": "exit", "params": None})
    proc.wait(timeout=5)
    assert proc.returncode == 0
finally:
    if proc.poll() is None:
        proc.kill()
print("LSP dynamic per-kind autocomplete OK!")
PY

echo "[5/5] Testing locals + rich for_each + nested ref apply/destroy..."
cat > "$TMP/work/locals_stack.dcf" <<EOF
//@schema \$dam/stack
name = locals-smoke
state = "$TMP/work/state.db"

locals {
  servers {
    web {
      size = "t3.small"
      port = 8080
    }
    api {
      size = "t3.medium"
      port = 9090
    }
  }
}

resources {
  server {
    kind = local.template_dcf
    for_each = \$locals.servers
    path = "$TMP/work/srv-\${each.key}.dcf"
    data {
      name = "\${each.key}"
      size = "\${each.size}"
      port = "\${each.port}"
    }
  }
  dns {
    kind = local.file
    for_each = \$locals.servers
    path = "$TMP/work/dns-\${each.key}.txt"
    content = "\${each.key}->\${ref.server[\${each.key}].path}"
  }
}
EOF

HOME="$TMP/home" "$DCF_BIN" check "$TMP/work/locals_stack.dcf"
HOME="$TMP/home" "$DAM" apply "$TMP/work/locals_stack.dcf"
grep -q "port = 8080" "$TMP/work/srv-web.dcf"
grep -q "web->$TMP/work/srv-web.dcf" "$TMP/work/dns-web.txt"
grep -q "api->$TMP/work/srv-api.dcf" "$TMP/work/dns-api.txt"
HOME="$TMP/home" "$DAM" destroy "$TMP/work/locals_stack.dcf"

echo "ALL v0.9 SMOKE CHECKS PASSED!"
