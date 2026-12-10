// Commands whose "failure" is a report: policy check, cost, test.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

import { Stack, DamError, isEvent } from '../src/index.js';
import {
  DAM, EXAMPLES_TESTING, DENY_POLICY, PRICES, skipNoDam, tmpdir, writeApiStack,
} from './helpers.js';

function apiStack(t) {
  const dir = tmpdir(t);
  const file = writeApiStack(dir);
  fs.writeFileSync(path.join(dir, 'deny.policy.dcf'), DENY_POLICY);
  fs.writeFileSync(path.join(dir, 'prices.dcf'), PRICES);
  return { dir, stack: new Stack({ file, damBin: DAM, vars: { msg: 'hi' } }) };
}

test('policyCheck: a denial returns the report', { skip: skipNoDam }, async (t) => {
  const { stack } = apiStack(t);
  const events = [];
  const r = await stack.policyCheck({ policy: 'deny.policy.dcf', onEvent: (ev) => events.push(ev) });
  assert.equal(r.ok, false);
  assert.equal(r.exit_code, 3);
  assert.equal(r.denies, 1);
  assert.equal(r.violations[0].rule, 'no-f');
  assert.equal(r.violations[0].address, 'f');
  const pe = events.find((e) => isEvent(e, 'policy_result'));
  assert.ok(pe, 'a policy_result event');
  assert.equal(pe.report.denies, 1);
});

test('plan with a denying policy raises, carrying the report', { skip: skipNoDam }, async (t) => {
  const { stack } = apiStack(t);
  const err = await stack.plan({ policy: 'deny.policy.dcf' }).then(() => assert.fail('plan passed'), (e) => e);
  assert.ok(err instanceof DamError);
  assert.equal(err.exitCode, 3);
  assert.equal(err.result.policy.denies, 1);
});

test('policyCheck needs a policy', { skip: skipNoDam }, async (t) => {
  const { stack } = apiStack(t);
  await assert.rejects(stack.policyCheck({ policy: [] }), TypeError);
});

test('cost: a report, and a failed gate returns the report', { skip: skipNoDam }, async (t) => {
  const { stack } = apiStack(t);
  const events = [];
  const r = await stack.cost({ prices: 'prices.dcf', onEvent: (ev) => events.push(ev) });
  assert.equal(r.ok, true);
  assert.equal(r.currency, 'USD');
  assert.equal(r.total.planned, 3);
  assert.deepEqual(r.resources.map((x) => [x.address, x.planned]), [['f', 1.5], ['s', 1.5]]);
  assert.ok(events.some((e) => isEvent(e, 'cost_result')));

  const gate = await stack.cost({ prices: 'prices.dcf', ceiling: 'local=1' });
  assert.equal(gate.ok, false);
  assert.equal(gate.exit_code, 1);
  assert.equal(gate.clouds[0].ok, false);
  assert.match(gate.problems[0], /above the ceiling/);
});

test('cost of a stack that does not parse raises', { skip: skipNoDam }, async (t) => {
  const { dir, stack } = apiStack(t);
  fs.writeFileSync(path.join(dir, 'stack.dcf'), 'name = {');
  await assert.rejects(stack.cost({ prices: 'prices.dcf' }), DamError);
});

test('test: examples/testing passes', { skip: skipNoDam }, async () => {
  const stack = new Stack({ dir: EXAMPLES_TESTING, damBin: DAM });
  const events = [];
  const r = await stack.test({ onEvent: (ev) => events.push(ev) });
  assert.equal(r.ok, true);
  assert.equal(r.passed, 5);
  assert.equal(r.failed, 0);
  assert.equal(r.files.length, 1);
  assert.ok(events.some((e) => isEvent(e, 'test_result')));
});

test('test: an explicit path, and failures return the result', { skip: skipNoDam }, async (t) => {
  const passing = await new Stack({ dir: tmpdir(t), damBin: DAM }).test({ paths: [EXAMPLES_TESTING] });
  assert.equal(passing.passed, 5);

  const dir = tmpdir(t);
  fs.writeFileSync(path.join(dir, 's.dcf'), `name = t
inputs { msg { type = string, default = hi } }
resources { f { kind = local.file, path = "./f.txt", content = "\${input.msg}" } }
`);
  fs.writeFileSync(path.join(dir, 's.test.dcf'), `stack = s.dcf
runs {
  good { command = plan, assert = [ { value = "\${plan.f.action}", condition { in = [create] }, message = "f is created" } ] }
  bad { command = plan, assert = [ { value = "\${plan.f.action}", condition { in = [none] }, message = "f is untouched" } ] }
}
`);
  const r = await new Stack({ dir, damBin: DAM }).test();
  assert.equal(r.ok, false);
  assert.equal(r.passed, 1);
  assert.equal(r.failed, 1);
  const bad = r.files[0].runs.find((x) => x.name === 'bad');
  assert.equal(bad.ok, false);
  assert.match(bad.failures[0], /f is untouched/);
});
