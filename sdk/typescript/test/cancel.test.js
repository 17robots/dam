// Timeouts, cancellation, and what the SDK does with odd output (fake dams).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';

import {
  Stack, DamError, DamCancelledError, DamTimeoutError, DamProtocolError, run,
} from '../src/index.js';
import { DAM, skipNoDam, tmpdir, fakeDam, alive } from './helpers.js';

/**
 * A 127.0.0.1 listener that accepts connections and never answers, and a stack whose
 * data source reads through it: `plan` hangs.
 */
async function hangingStack(t) {
  const sockets = new Set();
  const server = net.createServer((s) => { sockets.add(s); s.on('close', () => sockets.delete(s)); });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise((resolve) => {
    for (const s of sockets) s.destroy();
    server.close(() => resolve());
  }));
  const { port } = server.address();
  const dir = tmpdir(t);
  fs.writeFileSync(path.join(dir, 'slow.dcf'), `name = slow
providers = [ { kind = http, name = slow, endpoint = "http://127.0.0.1:${port}" } ]
data { x { kind = slow.thing } }
resources { f { kind = local.file, path = "./f.txt", content = "\${data.x.id}" } }
`);
  return new Stack({ file: path.join(dir, 'slow.dcf'), damBin: DAM });
}

test('timeoutMs ends a hanging plan, and dam is gone', { skip: skipNoDam }, async (t) => {
  const stack = await hangingStack(t);
  const events = [];
  const started = Date.now();
  // graceMs 7000 gives dam DAM_INTERRUPT_GRACE=1: it waits 1 s for the hanging read,
  // then stops and prints its result.
  const err = await stack.plan({ timeoutMs: 1000, graceMs: 7000, onEvent: (ev) => events.push(ev) })
    .then(() => assert.fail('the plan finished'), (e) => e);
  const took = Date.now() - started;
  assert.ok(err instanceof DamTimeoutError, `${err}`);
  assert.ok(err instanceof DamCancelledError);
  assert.ok(err instanceof DamError);
  assert.equal(err.reason, 'timeout');
  assert.equal(err.signal, null);
  assert.equal(err.exitCode, 130);
  assert.equal(err.result?.interrupted?.signal, 'SIGINT');
  assert.equal(err.command, 'plan');
  assert.equal(typeof err.stderr, 'string');
  assert.ok(took >= 900 && took < 5000, `took ${took} ms`);
  assert.equal(events[0]?.type, 'run_start', 'events arrive while dam runs');
  assert.ok(events.some((ev) => ev.type === 'run_interrupted'), 'events after the cancel arrive');
  assert.equal(alive(err.pid), false, 'the dam process is gone');
});

test('an AbortSignal cancels a hanging plan', { skip: skipNoDam }, async (t) => {
  const stack = await hangingStack(t);
  stack.env.DAM_INTERRUPT_GRACE = '0'; // the caller's setting wins: dam stops at once
  const ac = new AbortController();
  const p = stack.plan({ signal: ac.signal, onEvent: (ev) => { if (ev.type === 'run_start') setTimeout(() => ac.abort(), 200); } });
  const err = await p.then(() => assert.fail('the plan finished'), (e) => e);
  assert.ok(err instanceof DamCancelledError);
  assert.ok(!(err instanceof DamTimeoutError));
  assert.equal(err.reason, 'abort');
  assert.equal(err.result?.interrupted?.signal, 'SIGINT');
  assert.equal(alive(err.pid), false);
});

test('an aborted signal never starts dam', async () => {
  const ac = new AbortController();
  ac.abort();
  const stack = new Stack({ dir: '.', damBin: '/nonexistent/dam' });
  await assert.rejects(stack.stateList({ signal: ac.signal }), DamCancelledError);
});

test('DamRun.cancel stops a streamed plan', { skip: skipNoDam }, async (t) => {
  const stack = await hangingStack(t);
  stack.env.DAM_INTERRUPT_GRACE = '0';
  const r = stack.stream('plan');
  const types = [];
  await assert.rejects(async () => {
    for await (const ev of r) {
      types.push(ev.type);
      if (ev.type === 'run_start') r.cancel();
    }
  }, DamCancelledError);
  assert.equal(types[0], 'run_start');
  assert.ok(types.includes('run_interrupted'), `${types}`);
  await assert.rejects(r.result, DamCancelledError);
});

test('a dam that ignores SIGINT is killed after graceMs', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'stubborn', `trap '' INT
echo '{"schema":"dam.event/v1","seq":1,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"run_start","command":"plan","dam_version":"0"}'
exec sleep 30`);
  const stack = new Stack({ file: 's.dcf', dir, damBin: bin, graceMs: 300 });
  const started = Date.now();
  const err = await stack.plan({ timeoutMs: 200 }).then(() => assert.fail('finished'), (e) => e);
  assert.ok(err instanceof DamTimeoutError);
  assert.equal(err.signal, 'SIGKILL');
  assert.ok(Date.now() - started < 5000);
  assert.equal(alive(err.pid), false);
});

test('a dam that stops cleanly on SIGINT: the error carries its result', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'clean', `sleep 30 </dev/null >/dev/null 2>&1 &
pid=$!
trap 'kill $pid
echo "{\\"schema\\":\\"dam.event/v1\\",\\"seq\\":2,\\"type\\":\\"run_interrupted\\",\\"signal\\":\\"SIGINT\\",\\"stage\\":\\"stopping\\",\\"grace_ms\\":$((DAM_INTERRUPT_GRACE * 1000))}"
echo "{\\"schema\\":\\"dam.result/v1\\",\\"command\\":\\"apply\\",\\"ok\\":false,\\"exit_code\\":130,\\"dam_version\\":\\"x\\",\\"duration_ms\\":1,\\"diagnostics\\":[],\\"stack\\":\\"s\\",\\"created\\":1,\\"updated\\":0,\\"destroyed\\":0,\\"interrupted\\":{\\"signal\\":\\"SIGINT\\",\\"forced\\":false}}"
exit 130' INT
echo '{"schema":"dam.event/v1","seq":1,"type":"run_start"}'
wait`);
  const stack = new Stack({ file: 's.dcf', dir, damBin: bin });
  const events = [];
  const err = await stack.apply({ timeoutMs: 300, onEvent: (ev) => events.push(ev) })
    .then(() => assert.fail('finished'), (e) => e);
  assert.ok(err instanceof DamTimeoutError, `${err}`);
  assert.equal(err.exitCode, 130);
  assert.equal(err.signal, null);
  assert.equal(err.result.created, 1);
  assert.deepEqual(err.result.interrupted, { signal: 'SIGINT', forced: false });
  assert.deepEqual(events.map((ev) => ev.type), ['run_start', 'run_interrupted']);
  assert.equal(events[1].grace_ms, 4000, 'DAM_INTERRUPT_GRACE is the grace less 6 s');
});

test('DAM_INTERRUPT_GRACE and DAM_INTERRUPT_CLEANUP_GRACE: the grace less 6 s, unless set', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'grace', `printf '{"schema":"dam.result/v1","command":"state list","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[],"resources":[],"g":"%s","c":"%s"}\\n' "$DAM_INTERRUPT_GRACE" "$DAM_INTERRUPT_CLEANUP_GRACE"`);
  const g = async (stackOpts, callOpts = {}) =>
    (await new Stack({ dir, damBin: bin, ...stackOpts }).stateList(callOpts)).g;
  const saved = process.env.DAM_INTERRUPT_GRACE;
  delete process.env.DAM_INTERRUPT_GRACE;
  try {
    assert.equal(await g({}), '4');
    assert.equal(await g({ graceMs: 30_000 }), '24');
    assert.equal(await g({ graceMs: 6_500 }), '0');
    assert.equal(await g({ graceMs: 300 }), '0');
    assert.equal(await g({ graceMs: 30_000 }, { graceMs: 9_500 }), '3');
    assert.equal(await g({ env: { DAM_INTERRUPT_GRACE: '5' } }), '5');
    const c = async (stackOpts) => (await new Stack({ dir, damBin: bin, ...stackOpts }).stateList()).c;
    assert.equal(await c({}), '4');
    assert.equal(await c({ graceMs: 30_000 }), '24');
    assert.equal(await c({ env: { DAM_INTERRUPT_GRACE: '5' } }), '4');
    assert.equal(await c({ env: { DAM_INTERRUPT_CLEANUP_GRACE: '300' } }), '300');
    process.env.DAM_INTERRUPT_GRACE = '4';
    assert.equal(await g({}), '4');
    assert.equal((await run(['state', 'list'], { damBin: bin, cwd: dir })).g, '4');
    delete process.env.DAM_INTERRUPT_GRACE;
    assert.equal((await run(['state', 'list'], { damBin: bin, cwd: dir, graceMs: 8_000 })).g, '2');
  } finally {
    if (saved === undefined) delete process.env.DAM_INTERRUPT_GRACE; else process.env.DAM_INTERRUPT_GRACE = saved;
  }
});

test('an unknown result schema is a DamProtocolError', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'newer', `echo '{"schema":"dam.result/v2","command":"state list","ok":true,"exit_code":0}'`);
  const err = await new Stack({ dir, damBin: bin }).stateList().then(() => assert.fail('passed'), (e) => e);
  assert.ok(err instanceof DamProtocolError);
  assert.equal(err.schema, 'dam.result/v2');
  assert.match(err.message, /newer than the SDK/);
});

test('unknown event types and fields are passed on, not refused', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'future', `echo 'not json'
echo '{"schema":"dam.event/v1","seq":1,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"teleport","where":"mars"}'
echo '{"schema":"something.else/v9"}'
echo '{"schema":"dam.result/v1","command":"state list","ok":true,"exit_code":0,"dam_version":"9","duration_ms":0,"diagnostics":[],"resources":[],"new_field":42}'`);
  const events = [];
  const r = await new Stack({ dir, damBin: bin }).stateList({ onEvent: (ev) => events.push(ev) });
  assert.deepEqual(r.resources, []);
  assert.equal(r.new_field, 42);
  assert.equal(r.raw.new_field, 42);
  assert.equal(events.length, 1);
  assert.equal(events[0].type, 'teleport');
  assert.equal(events[0].where, 'mars');
});

test('no result line (a crash) is a DamError with the stderr tail', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'crash', `echo 'panic: something broke' >&2
exit 70`);
  const err = await new Stack({ dir, damBin: bin }).stateList().then(() => assert.fail('passed'), (e) => e);
  assert.ok(err instanceof DamError);
  assert.equal(err.exitCode, 70);
  assert.equal(err.result, null);
  assert.match(err.stderr, /panic: something broke/);
  assert.match(err.message, /without a result.*panic: something broke/);
});

test('a missing binary is a DamError', async () => {
  const err = await new Stack({ dir: '.', damBin: '/nonexistent/dam' }).stateList()
    .then(() => assert.fail('passed'), (e) => e);
  assert.ok(err instanceof DamError);
  assert.match(err.message, /cannot run dam/);
});

test('arguments, environment, working directory and DAM_BIN', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'echoer', `printf '%s\\n' "$@" > args.txt
printf '%s|%s|%s\\n' "$DAM_WORKSPACE" "$EXTRA" "$PWD" > env.txt
echo '{"schema":"dam.result/v1","command":"plan","ok":true,"exit_code":2,"dam_version":"9","duration_ms":0,"diagnostics":[]}'`);
  const stack = new Stack({
    file: path.join(dir, 'stack.dcf'), workspace: 'ws', env: { EXTRA: 'x' }, damBin: bin,
    vars: { msg: 'hi', n: 1 }, statePath: 'st.db',
  });
  await stack.plan({
    out: 'p.json', targets: ['a', 'b'], replace: ['c'], refresh: false, policy: 'p.dcf',
    vars: { n: 2 }, extraArgs: ['--lock-test'],
  });
  const args = fs.readFileSync(path.join(dir, 'args.txt'), 'utf8').trim().split('\n');
  assert.deepEqual(args, [
    'plan', 'stack.dcf', '--detailed-exitcode', '--out', 'p.json', '--target', 'a', '--target', 'b',
    '--replace', 'c', '--refresh=false', '--policy', 'p.dcf', '--state', 'st.db',
    '--vars-json', '{"msg":"hi","n":2}', '--lock-test', '--output', 'json', '--events', 'jsonl',
  ]);
  const [ws, extra, cwd] = fs.readFileSync(path.join(dir, 'env.txt'), 'utf8').trim().split('|');
  assert.equal(ws, 'ws');
  assert.equal(extra, 'x');
  assert.equal(fs.realpathSync(cwd), fs.realpathSync(dir));

  // DAM_BIN, when no damBin is given; and run() for any command.
  const saved = process.env.DAM_BIN;
  process.env.DAM_BIN = bin;
  try {
    const r = await run(['project', 'plan'], { cwd: dir });
    assert.equal(r.ok, true);
    const a2 = fs.readFileSync(path.join(dir, 'args.txt'), 'utf8').trim().split('\n');
    assert.deepEqual(a2, ['project', 'plan', '--output', 'json', '--events', 'jsonl']);
  } finally {
    if (saved === undefined) delete process.env.DAM_BIN; else process.env.DAM_BIN = saved;
  }
});
