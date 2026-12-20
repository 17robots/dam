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
cat > stdin.txt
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
    '--vars-json', '-', '--lock-test', '--output', 'json', '--events', 'jsonl',
  ]);
  const stdin = fs.readFileSync(path.join(dir, 'stdin.txt'), 'utf8');
  assert.deepEqual(JSON.parse(stdin), { msg: 'hi', n: 2 });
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

test('vars sent over stdin are never retained in DamError.args', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'fail', `cat >/dev/null
echo '{"schema":"dam.result/v1","command":"plan","ok":false,"exit_code":1,"dam_version":"x","duration_ms":0,"diagnostics":[{"severity":"error","message":"boom"}]}'
exit 1`);
  const stack = new Stack({ file: path.join(dir, 'stack.dcf'), damBin: bin, vars: { pw: 'super-secret-pw' } });
  const err = await stack.plan().then(() => assert.fail('passed'), (e) => e);
  assert.ok(err instanceof DamError);
  assert.ok(err.args.includes('--vars-json'));
  assert.ok(err.args.includes('-'));
  assert.ok(!err.args.join(' ').includes('super-secret-pw'));
});

test('CLI flag injection is rejected across options', async (t) => {
  const dir = tmpdir(t);
  const stack = new Stack({ file: 'stack.dcf', dir, damBin: '/nonexistent/dam' });
  const calls = [
    () => new Stack({ file: '--evil.dcf', dir, damBin: '/nonexistent/dam' }).plan(),
    () => new Stack({ file: 'stack.dcf', dir, statePath: '--evil', damBin: '/nonexistent/dam' }).plan(),
    () => stack.plan({ out: '--evil' }),
    () => stack.plan({ targets: ['--evil'] }),
    () => stack.plan({ replace: ['-r'] }),
    () => stack.plan({ policy: '--events-file=/tmp/x' }),
    () => stack.apply({ planFile: '--evil' }),
    () => stack.destroy({ targets: ['--evil'] }),
    () => stack.output({ stackName: '--evil' }),
    () => stack.policyCheck({ policy: '--evil' }),
    () => stack.policyCheck({ policy: 'p.dcf', planFile: '--evil' }),
    () => stack.cost({ prices: '--evil' }),
    () => stack.cost({ prices: 'p.dcf', ceiling: '-5' }),
    () => stack.cost({ prices: 'p.dcf', ceiling: ['--evil'] }),
    () => stack.cost({ prices: 'p.dcf', ceiling: { '--evil': 10 } }),
    () => stack.cost({ prices: 'p.dcf', ceiling: { aws: -1 } }),
    () => stack.cost({ prices: 'p.dcf', approved: '--evil' }),
    () => stack.cost({ prices: 'p.dcf', phase: '--evil' }),
    () => stack.cost({ prices: 'p.dcf', maxCeiling: '-1' }),
    () => stack.cost({ prices: 'p.dcf', planFile: '--evil' }),
    () => stack.test({ paths: ['--allow-real'] }),
    () => stack.test({ filter: '--allow-real' }),
  ];
  for (const fn of calls) {
    await assert.rejects(fn, TypeError);
  }
});

test('apply({ planFile, vars: {} }) treats empty vars as no vars', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'ok', `echo '{"schema":"dam.result/v1","command":"apply","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[]}'`);
  const stack = new Stack({ file: path.join(dir, 'stack.dcf'), damBin: bin });
  const r = await stack.apply({ planFile: 'saved.plan', vars: {} });
  assert.equal(r.ok, true);
  await assert.rejects(stack.apply({ planFile: 'saved.plan', vars: { a: 1 } }), TypeError);
});

test('async onEvent is awaited before execute settles, and async rejections fail the call', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'ev', `echo '{"schema":"dam.event/v1","seq":1,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"run_start","command":"state list","dam_version":"1"}'
echo '{"schema":"dam.result/v1","command":"state list","ok":true,"exit_code":0,"dam_version":"1","duration_ms":0,"diagnostics":[],"resources":[]}'`);
  const stack = new Stack({ dir, damBin: bin });
  let completed = false;
  await stack.stateList({
    onEvent: async () => {
      await new Promise((r) => setTimeout(r, 80));
      completed = true;
    },
  });
  assert.equal(completed, true, 'async onEvent finished before stateList resolved');

  const boom = new Error('async boom');
  await assert.rejects(
    stack.stateList({
      onEvent: async () => {
        await new Promise((r) => setTimeout(r, 40));
        throw boom;
      },
    }),
    (e) => e === boom,
  );

  // Async onStderr rejection also fails the call and stops further onStderr invocations.
  const errBin = fakeDam(dir, 'errlines', `echo line1 >&2
echo line2 >&2
echo '{"schema":"dam.result/v1","command":"state list","ok":true,"exit_code":0,"dam_version":"1","duration_ms":0,"diagnostics":[],"resources":[]}'`);
  const stderrBoom = new Error('stderr boom');
  await assert.rejects(
    new Stack({ dir, damBin: errBin }).stateList({
      onStderr: async () => {
        await new Promise((r) => setTimeout(r, 20));
        throw stderrBoom;
      },
    }),
    (e) => e === stderrBoom,
  );
});

test('timeoutMs <= 0, NaN timeoutMs, NaN graceMs, and late cancel with ok=true', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'grace', `printf '{"schema":"dam.result/v1","command":"state list","ok":true,"exit_code":0,"dam_version":"x","duration_ms":0,"diagnostics":[],"resources":[],"g":"%s"}\\n' "$DAM_INTERRUPT_GRACE"`);
  const stack = new Stack({ dir, damBin: bin });
  await assert.rejects(stack.stateList({ timeoutMs: 0 }), DamTimeoutError);
  await assert.rejects(stack.stateList({ timeoutMs: -5 }), DamTimeoutError);
  await assert.rejects(stack.stateList({ timeoutMs: Number.NaN }), TypeError);

  const saved = process.env.DAM_INTERRUPT_GRACE;
  delete process.env.DAM_INTERRUPT_GRACE;
  try {
    const r = await stack.stateList({ graceMs: Number.NaN });
    assert.equal(r.g, '4', 'NaN graceMs falls back to DEFAULT_GRACE_MS');
  } finally {
    if (saved === undefined) delete process.env.DAM_INTERRUPT_GRACE; else process.env.DAM_INTERRUPT_GRACE = saved;
  }

  // Late cancel when dam already printed ok=true resolves cleanly (matching Go & Python).
  const lateBin = fakeDam(dir, 'late', `trap '' INT
echo '{"schema":"dam.event/v1","seq":1,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"run_start","command":"state list","dam_version":"1"}'
sleep 0.15
echo '{"schema":"dam.result/v1","command":"state list","ok":true,"exit_code":0,"dam_version":"1","duration_ms":0,"diagnostics":[],"resources":[]}'`);
  const ac = new AbortController();
  const okRes = await new Stack({ dir, damBin: lateBin }).stateList({
    signal: ac.signal,
    onEvent: (ev) => { if (ev.type === 'run_start') ac.abort(); },
  });
  assert.equal(okRes.ok, true);
});

test('DamRun.events() streams thousands of events in order (O(1) queue compaction)', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'many', `i=1
while [ "$i" -le 2500 ]; do
  printf '{"schema":"dam.event/v1","seq":%d,"time":"2026-01-01T00:00:00Z","elapsed_ms":0,"type":"custom"}\\n' "$i"
  i=$((i + 1))
done
echo '{"schema":"dam.result/v1","command":"state list","ok":true,"exit_code":0,"dam_version":"1","duration_ms":0,"diagnostics":[],"resources":[]}'`);
  const stack = new Stack({ dir, damBin: bin });
  const r = stack.stream('stateList');
  let count = 0;
  for await (const ev of r) {
    count += 1;
    assert.equal(ev.seq, count);
  }
  assert.equal(count, 2500);
  assert.equal((await r.result).ok, true);
});

test('output(), cost() options, and run() multi-word command inference', async (t) => {
  const dir = tmpdir(t);
  const bin = fakeDam(dir, 'multi', `printf '%s\\n' "$@" > args.txt
echo '{"schema":"dam.result/v1","command":"output","ok":true,"exit_code":0,"dam_version":"1","duration_ms":0,"diagnostics":[],"outputs":{"a":1},"items":[{"stack":"s","name":"a","value":1,"sensitive":false}]}'`);
  const stack = new Stack({ file: path.join(dir, 'stack.dcf'), damBin: bin });
  const outRes = await stack.output({ stackName: 's' });
  assert.deepEqual(outRes.outputs, { a: 1 });
  assert.equal(outRes.items[0].name, 'a');
  assert.deepEqual(await stack.outputs({ stackName: 's' }), { a: 1 });

  await stack.cost({
    prices: 'prices.dcf',
    ceiling: ['aws=10', 'gcp=20'],
    maxCeiling: 50,
    planFile: 'saved.plan',
  });
  const costArgs = fs.readFileSync(path.join(dir, 'args.txt'), 'utf8').trim().split('\n');
  assert.ok(costArgs.includes('--max-ceiling'));
  assert.ok(costArgs.includes('50'));
  assert.ok(costArgs.includes('--plan'));
  assert.ok(costArgs.includes('saved.plan'));
  assert.ok(costArgs.includes('aws=10'));
  assert.ok(costArgs.includes('gcp=20'));

  // run() infers "state list" on error.
  const crashBin = fakeDam(dir, 'crash2', 'exit 1');
  const err = await run(['state', 'list', '--state', 'x.db'], { damBin: crashBin, cwd: dir })
    .then(() => assert.fail('passed'), (e) => e);
  assert.ok(err instanceof DamError);
  assert.equal(err.command, 'state list');
});
