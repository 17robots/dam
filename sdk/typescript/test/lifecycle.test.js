// The stack lifecycle against the real dam: plan, apply, outputs, state, drift,
// refresh, saved plans, workspaces, destroy, errors, streaming.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

import {
  Stack, DamError, version, isEvent, RESULT_SCHEMA, EVENT_SCHEMA,
} from '../src/index.js';
import { DAM, skipNoDam, tmpdir, writeApiStack } from './helpers.js';

const SECRET = 'hunter2';

/** A Stack over the api fixture in a fresh temp dir. */
function apiStack(t, options = {}) {
  const dir = tmpdir(t);
  const file = writeApiStack(dir);
  return { dir, stack: new Stack({ file, damBin: DAM, vars: { msg: 'hi' }, ...options }) };
}

function noSecret(label, value) {
  assert.ok(!JSON.stringify(value).includes(SECRET), `${label} contains the sensitive value`);
}

test('version names the API schemas', { skip: skipNoDam }, async () => {
  const v = await version({ damBin: DAM });
  assert.equal(v.ok, true);
  assert.equal(v.schema, RESULT_SCHEMA);
  assert.match(v.version, /^\d+\.\d+/);
  assert.ok(v.api.result.includes('dam.result/v1'));
  assert.ok(v.api.event.includes('dam.event/v1'));
  assert.equal(v.raw, v);
});

test('plan, apply, outputs, state list, drift, refresh, destroy', { skip: skipNoDam }, async (t) => {
  const { dir, stack } = apiStack(t);

  // plan: changes are ok (exit 2)
  const planned = [];
  const plan = await stack.plan({ onEvent: (ev) => { if (isEvent(ev, 'resource_planned')) planned.push(ev.address); } });
  assert.equal(plan.ok, true);
  assert.equal(plan.exit_code, 2);
  assert.equal(plan.has_changes, true);
  assert.equal(plan.create, 2);
  assert.deepEqual(plan.resources.map((r) => [r.address, r.action]), [['f', 'create'], ['s', 'create']]);
  assert.deepEqual(planned.sort(), ['f', 's']);
  noSecret('plan', plan);

  // apply: outputs, operation events, seq order, masking
  const events = [];
  const stderr = [];
  const applied = await stack.apply({ onEvent: (ev) => events.push(ev), onStderr: (l) => stderr.push(l) });
  assert.equal(applied.ok, true);
  assert.equal(applied.created, 2);
  assert.deepEqual(applied.outputs, { msg: 'hi', path: './out/f.txt', secret: '<sensitive>' });
  assert.ok(applied.run_id >= 1);
  noSecret('apply result', applied);
  for (const ev of events) {
    assert.equal(ev.schema, EVENT_SCHEMA);
    noSecret(`event ${ev.type}`, ev);
  }
  for (let i = 1; i < events.length; i++) assert.ok(events[i].seq > events[i - 1].seq, 'seq increases');
  assert.equal(events[0].type, 'run_start');
  assert.equal(events[events.length - 1].type, 'run_end');
  const starts = events.filter((e) => isEvent(e, 'resource_op_start'));
  const ends = events.filter((e) => isEvent(e, 'resource_op_end'));
  assert.deepEqual(starts.map((e) => e.address).sort(), ['f', 's']);
  assert.deepEqual(ends.map((e) => e.address).sort(), ['f', 's']);
  for (const end of ends) {
    assert.equal(end.ok, true);
    assert.equal(end.op, 'create');
    assert.ok(end.duration_ms >= 0);
    assert.ok(starts.find((s) => s.address === end.address).seq < end.seq);
  }
  assert.ok(events.some((e) => e.type === 'outputs'));
  assert.ok(stderr.length > 0, 'human log lines reach onStderr');
  assert.equal(fs.readFileSync(path.join(dir, 'out/s.txt'), 'utf8'), SECRET);

  // outputs
  const outputs = await stack.outputs();
  assert.deepEqual(outputs, { msg: 'hi', path: './out/f.txt', secret: '<sensitive>' });
  assert.deepEqual(await stack.outputs({ stackName: 'api' }), outputs);

  // state list
  const state = await stack.stateList();
  assert.deepEqual(state.resources.map((r) => r.address), ['f', 's']);
  assert.equal(state.resources[0].kind, 'local.file');

  // drift: none, then drift after a var changes
  const still = await stack.drift();
  assert.equal(still.ok, true);
  assert.equal(still.exit_code, 0);
  assert.equal(still.drifted, false);
  const drift = await stack.drift({ vars: { msg: 'changed' } });
  assert.equal(drift.ok, true);
  assert.equal(drift.exit_code, 2);
  assert.equal(drift.drifted, true);
  assert.equal(drift.update, 1);

  // refresh
  const refresh = await stack.refresh();
  assert.equal(refresh.ok, true);
  assert.equal(refresh.checked, 2);

  // destroy
  const destroyed = await stack.destroy();
  assert.equal(destroyed.ok, true);
  assert.equal(destroyed.destroyed, 2);
  assert.deepEqual(fs.readdirSync(path.join(dir, 'out')), []);
  assert.deepEqual((await stack.stateList()).resources, []);
});

test('a saved plan, then apply of it; vars with a list and an int', { skip: skipNoDam }, async (t) => {
  const { dir, stack } = apiStack(t, { vars: { msg: 'hi', n: 3, tags: ['a', 'b'] } });
  const plan = await stack.plan({ out: 'p.plan' });
  assert.equal(plan.plan_file, 'p.plan');
  assert.ok(fs.existsSync(path.join(dir, 'p.plan')));
  assert.equal(plan.resources[0].diffs.some((d) => d.includes('hi 3 [a, b]')), true);

  await assert.rejects(stack.apply({ planFile: 'p.plan', vars: { msg: 'x' } }), TypeError);

  const applied = await stack.apply({ planFile: 'p.plan' });
  assert.equal(applied.ok, true);
  assert.equal(applied.plan_file, 'p.plan');
  assert.equal(applied.created, 2);
  assert.equal(fs.readFileSync(path.join(dir, 'out/f.txt'), 'utf8'), 'hi 3 [a, b]');
});

test('workspaces keep separate state', { skip: skipNoDam }, async (t) => {
  const { dir, stack: a } = apiStack(t, { workspace: 'a' });
  const b = new Stack({ file: 'stack.dcf', dir, damBin: DAM, workspace: 'b', vars: { msg: 'hi' } });
  await a.apply();
  assert.equal((await a.stateList()).resources.length, 2);
  assert.deepEqual((await b.stateList()).resources, []);
  await a.destroy();
});

test('statePath goes to --state', { skip: skipNoDam }, async (t) => {
  const { dir, stack } = apiStack(t, { statePath: 'st/x.db' });
  await stack.apply();
  assert.ok(fs.existsSync(path.join(dir, 'st/x.db')));
  assert.equal((await stack.stateList()).resources.length, 2);
  const other = new Stack({ dir, damBin: DAM });
  assert.deepEqual((await other.stateList()).resources, []);
});

test('a missing stack is a DamError with an error diagnostic', { skip: skipNoDam }, async (t) => {
  const dir = tmpdir(t);
  const stack = new Stack({ file: 'missing.dcf', dir, damBin: DAM });
  const err = await stack.plan().then(() => assert.fail('plan of a missing stack succeeded'), (e) => e);
  assert.ok(err instanceof DamError);
  assert.equal(err.command, 'plan');
  assert.equal(err.exitCode, 1);
  assert.equal(err.result.ok, false);
  assert.equal(err.diagnostics[0].severity, 'error');
  assert.equal(err.diagnostics[0].message, "cannot read stack 'missing.dcf'");
  assert.match(err.message, /cannot read stack 'missing.dcf'/);
  assert.match(err.stderr, /missing\.dcf/);
});

test('stream: iterate events, then the result', { skip: skipNoDam }, async (t) => {
  const { stack } = apiStack(t);
  const seen = [];
  const run = stack.stream('apply', { onEvent: (ev) => seen.push(ev.seq) });
  const types = [];
  for await (const ev of run) types.push(ev.type);
  const result = await run.result;
  assert.equal(result.created, 2);
  assert.equal(types[0], 'run_start');
  assert.equal(types[types.length - 1], 'run_end');
  assert.ok(types.includes('resource_op_end'));
  assert.equal(seen.length, types.length, 'the onEvent callback also runs');

  // outputs() through stream resolves to the map
  const out = stack.stream('outputs');
  const outTypes = [];
  for await (const ev of out.events()) outTypes.push(ev.type);
  assert.deepEqual(await out.result, { msg: 'hi', path: './out/f.txt', secret: '<sensitive>' });
  assert.deepEqual(outTypes, ['run_start', 'run_end']);
});

test('stream: a failed call throws from the iterator', { skip: skipNoDam }, async (t) => {
  const dir = tmpdir(t);
  const stack = new Stack({ file: 'missing.dcf', dir, damBin: DAM });
  const run = stack.stream('plan');
  const types = [];
  await assert.rejects(async () => { for await (const ev of run) types.push(ev.type); }, DamError);
  assert.ok(types.includes('diagnostic'));
  await assert.rejects(run.result, DamError);
});

test('an event callback that throws stops the call with its error', { skip: skipNoDam }, async (t) => {
  const { stack } = apiStack(t);
  const boom = new Error('boom');
  await assert.rejects(stack.plan({ onEvent: () => { throw boom; } }), (e) => e === boom);
});

test('the example runs', { skip: skipNoDam }, async () => {
  const { execFile } = await import('node:child_process');
  const example = path.join(path.dirname(new URL(import.meta.url).pathname), '../examples/local-file.js');
  const out = await new Promise((resolve, reject) => {
    execFile(process.execPath, [example], { env: { ...process.env, DAM_BIN: DAM } }, (err, stdout, stderr) => {
      if (err) reject(new Error(`${err.message}\n${stderr}`)); else resolve(stdout);
    });
  });
  assert.match(out, /file says: hello from the SDK/);
  assert.match(out, /destroyed 1/);
});
