// Shared test fixtures: the dam binary, temp directories, stack files, fake dams.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
export const SDK_DIR = path.resolve(here, '..');
export const DAM = path.resolve(process.env.DAM_BIN || path.join(SDK_DIR, '../../build/dam'));
export const EXAMPLES_TESTING = path.resolve(SDK_DIR, '../../examples/testing');

/** A reason to skip (dam is missing), or false. */
export const skipNoDam = fs.existsSync(DAM)
  ? false
  : `dam binary not found at ${DAM}: build dam or set DAM_BIN`;

/** A new temp directory, removed when the test `t` ends. */
export function tmpdir(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dam-sdk-ts-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

export const API_STACK = `name = api
inputs {
  msg { type = string }
  n { type = int, default = 1 }
  tags { type = list, default = [] }
  pw { type = string, default = hunter2, sensitive = true }
}
resources {
  f { kind = local.file, path = "./out/f.txt", content = "\${input.msg} \${input.n} \${input.tags}" }
  s { kind = local.file, path = "./out/s.txt", content = "\${input.pw}" }
}
outputs {
  msg = "\${input.msg}"
  path = "\${ref.f.path}"
  secret = { value = "\${input.pw}", sensitive = true }
}
`;

export const DENY_POLICY = `rules {
  "no-f" {
    kinds = ["local.file"]
    forbid { path = "./out/f.txt" }
    message = "f is not allowed"
  }
}
`;

export const PRICES = `prices {
  "local.file" { flat = 1.50 }
}
`;

/** Writes the api stack (and its out/ directory) into dir; returns the stack path. */
export function writeApiStack(dir) {
  fs.mkdirSync(path.join(dir, 'out'), { recursive: true });
  const file = path.join(dir, 'stack.dcf');
  fs.writeFileSync(file, API_STACK);
  return file;
}

/** Writes an executable shell script standing in for dam; returns its path. */
export function fakeDam(dir, name, body) {
  const file = path.join(dir, name);
  fs.writeFileSync(file, `#!/bin/sh\n${body}\n`, { mode: 0o755 });
  return file;
}

/** True while a process with this pid exists. */
export function alive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return e.code === 'EPERM';
  }
}
