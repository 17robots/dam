// plan, apply, outputs and destroy of a stack with one local file, printing the
// events as dam writes them. Everything happens in a temp directory.
//
//   DAM_BIN=../../build/dam node examples/local-file.js     (from sdk/typescript)
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { Stack, DamError, isEvent, version } from '../src/index.js';

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dam-example-'));
try {
  fs.writeFileSync(path.join(dir, 'hello.dcf'), `name = hello
inputs { greeting { type = string } }
resources { f { kind = local.file, path = "./hello.txt", content = "\${input.greeting}" } }
outputs { path = "\${ref.f.path}" }
`);

  const v = await version();
  console.log(`dam ${v.version} speaks ${v.api.result.join(', ')} and ${v.api.event.join(', ')}`);

  const stack = new Stack({ file: path.join(dir, 'hello.dcf'), vars: { greeting: 'hello from the SDK' } });

  /** @param {import('../index.js').DamEvent} ev */
  const print = (ev) => {
    if (isEvent(ev, 'resource_planned')) console.log(`  #${ev.seq} planned ${ev.address}: ${ev.action}`);
    else if (isEvent(ev, 'resource_op_end')) console.log(`  #${ev.seq} ${ev.op} ${ev.address}: ${ev.ok ? 'ok' : ev.error} (${ev.duration_ms} ms)`);
    else console.log(`  #${ev.seq} ${ev.type}`);
  };

  console.log('plan');
  const plan = await stack.plan({ onEvent: print });
  console.log(`=> ${plan.create} to create, has_changes=${plan.has_changes}`);

  console.log('apply (streamed)');
  const run = stack.stream('apply');
  for await (const ev of run) print(ev);
  const applied = await run.result;
  console.log(`=> run ${applied.run_id}: created ${applied.created}`);

  console.log('outputs', await stack.outputs());
  console.log('file says:', fs.readFileSync(path.join(dir, 'hello.txt'), 'utf8'));

  console.log('destroy');
  const destroyed = await stack.destroy({ onEvent: print, timeoutMs: 60_000 });
  console.log(`=> destroyed ${destroyed.destroyed}`);
} catch (e) {
  if (e instanceof DamError) {
    console.error(`${e.message}\n${e.diagnostics.map((d) => `  ${d.severity}: ${d.message}`).join('\n')}`);
    process.exitCode = 1;
  } else {
    throw e;
  }
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
