// @17robots/dam: a thin client for dam's Automation API (docs/automation.md).
//
// It runs the dam binary with `--output json --events jsonl`, hands every
// dam.event/v1 line to a callback (or an async iterator) while dam runs, and returns
// the dam.result/v1 object of the last line. Node built-ins only.
//
// Results and events are the objects dam printed, with their wire field names
// (snake_case), so fields a newer dam adds are there too; each also carries a
// non-enumerable `raw` property (the same object) for parity with the other SDKs.

import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import path from 'node:path';
import process from 'node:process';

/** The result schema this SDK speaks. */
export const RESULT_SCHEMA = 'dam.result/v1';
/** The event schema this SDK speaks. */
export const EVENT_SCHEMA = 'dam.event/v1';
/**
 * How long dam gets after SIGINT before SIGKILL, unless `graceMs` says otherwise. dam
 * lets the operations in flight finish for `DAM_INTERRUPT_GRACE` seconds, then records
 * them, unlocks and prints its result; the SDK sets it to the grace less 6 s unless the
 * environment does.
 */
export const DEFAULT_GRACE_MS = 10_000;
/** How much of dam's stderr an error keeps (the tail). */
export const STDERR_TAIL_CHARS = 64 * 1024;
// After dam exits, how long its stdout/stderr may stay open (a child process of dam
// holding them) before they are closed from this side.
const PIPE_DRAIN_MS = 2_000;

// ---------------------------------------------------------------------------
// Errors

/** A dam command failed, ended without a result, or could not be started. */
export class DamError extends Error {
  /**
   * @param {string} message
   * @param {{command?: string, args?: string[], exitCode?: number|null, signal?: string|null,
   *   result?: any, stderr?: string, pid?: number, cause?: unknown}} [details]
   */
  constructor(message, details = {}) {
    super(message, details.cause === undefined ? undefined : { cause: details.cause });
    this.name = 'DamError';
    /** The dam command (`plan`, `state list`, ...). */
    this.command = details.command ?? '';
    /** The arguments dam ran with (without the binary). */
    this.args = details.args ?? [];
    /** dam's exit code; null when it was killed by a signal or never started. */
    this.exitCode = details.exitCode ?? null;
    /** The signal that ended dam, if one did. */
    this.signal = details.signal ?? null;
    /** The dam.result/v1 object, when dam printed one. */
    this.result = details.result ?? null;
    /** The result's diagnostics ([] without a result). */
    this.diagnostics = Array.isArray(details.result?.diagnostics) ? details.result.diagnostics : [];
    /** The last 64 KiB of dam's stderr. */
    this.stderr = details.stderr ?? '';
    /** dam's process id, when it started. */
    this.pid = details.pid;
  }
}

/**
 * The call was cancelled (an AbortSignal or DamRun.cancel). `result` is dam's result
 * (`interrupted` set, exit 130) when it stopped cleanly, null when it was killed.
 */
export class DamCancelledError extends DamError {
  /** @param {string} message @param {any} [details] */
  constructor(message, details = {}) {
    super(message, details);
    this.name = 'DamCancelledError';
    /** @type {'abort'|'timeout'} */
    this.reason = details.reason ?? 'abort';
  }
}

/** The call ran longer than its `timeoutMs`. */
export class DamTimeoutError extends DamCancelledError {
  /** @param {string} message @param {any} [details] */
  constructor(message, details = {}) {
    super(message, { ...details, reason: 'timeout' });
    this.name = 'DamTimeoutError';
  }
}

/** dam printed a result or event schema this SDK does not know (a newer dam). */
export class DamProtocolError extends DamError {
  /** @param {string} message @param {any} [details] */
  constructor(message, details = {}) {
    super(message, details);
    this.name = 'DamProtocolError';
    /** The schema dam printed. */
    this.schema = details.schema ?? '';
  }
}

// ---------------------------------------------------------------------------
// Running dam

/** @param {string|undefined} explicit */
function resolveBin(explicit) {
  const bin = explicit || process.env.DAM_BIN || 'dam';
  // A relative path with a slash would otherwise be looked up from dam's cwd.
  return bin.includes('/') || bin.includes(path.sep) ? path.resolve(bin) : bin;
}

/** @param {object} obj */
function withRaw(obj) {
  Object.defineProperty(obj, 'raw', { value: obj, enumerable: false, configurable: true });
  return obj;
}

/**
 * The environment with DAM_INTERRUPT_GRACE (dam's wait for the operations in flight
 * after SIGINT) and DAM_INTERRUPT_CLEANUP_GRACE (how long after SIGINT `dam test` may
 * go on destroying what its runs made) each set to the grace less 6 s (dam's forced
 * stop takes at most 5 s), so dam can push and unlock before SIGKILL, unless it is
 * set already.
 * @param {Record<string, string|undefined>} env @param {number} graceMs
 */
const INTERRUPT_GRACE_MARGIN_MS = 6000;

function withInterruptGrace(env, graceMs) {
  const secs = String(Math.max(0, Math.floor((graceMs - INTERRUPT_GRACE_MARGIN_MS) / 1000)));
  const out = { ...env };
  if (out.DAM_INTERRUPT_GRACE === undefined) out.DAM_INTERRUPT_GRACE = secs;
  if (out.DAM_INTERRUPT_CLEANUP_GRACE === undefined) out.DAM_INTERRUPT_CLEANUP_GRACE = secs;
  return out;
}

/** @param {string} text */
function lastLine(text) {
  const lines = text.split('\n').map((l) => l.trim()).filter(Boolean);
  return lines.length ? lines[lines.length - 1] : '';
}

/** @param {any} result */
function failureSummary(result, stderr) {
  const errors = (result?.diagnostics ?? []).filter((d) => d && d.severity === 'error').map((d) => d.message);
  if (errors.length) return errors.join('; ');
  return lastLine(stderr);
}

/**
 * Runs dam once. Resolves with the result (whatever `ok` says); rejects when dam
 * could not start, was cancelled, printed an unknown schema or no result.
 *
 * @param {string[]} args
 * @param {{bin: string, cwd: string, env: Record<string, string|undefined>, command: string,
 *   onEvent?: (ev: any) => unknown, onStderr?: (line: string) => void, signal?: AbortSignal,
 *   timeoutMs?: number, graceMs?: number}} o
 * @returns {Promise<{result: any, exitCode: number|null, signal: string|null, stderr: string, pid: number|undefined}>}
 */
function execute(args, o) {
  const fullArgs = [...args, '--output', 'json', '--events', 'jsonl'];
  const command = o.command;
  const graceMs = o.graceMs ?? DEFAULT_GRACE_MS;
  return new Promise((resolve, reject) => {
    if (o.signal?.aborted) {
      reject(new DamCancelledError(`dam ${command} was cancelled before it started`, {
        command, args: fullArgs, cause: o.signal.reason,
      }));
      return;
    }

    let child;
    try {
      child = spawn(o.bin, fullArgs, {
        cwd: o.cwd, env: withInterruptGrace(o.env, graceMs), stdio: ['ignore', 'pipe', 'pipe'],
      });
    } catch (e) {
      reject(new DamError(`cannot run dam (${o.bin}): ${/** @type {Error} */ (e).message}`, {
        command, args: fullArgs, cause: e,
      }));
      return;
    }

    let settled = false;
    let exited = false;
    /** @type {any} */ let result = null;
    /** @type {string|null} */ let unknownSchema = null;
    /** @type {{reason: 'abort'|'timeout'|'callback', cause: unknown}|null} */ let stop = null;
    let stderr = '';
    /** @type {NodeJS.Timeout|undefined} */ let timeoutTimer;
    /** @type {NodeJS.Timeout|undefined} */ let killTimer;
    /** @type {NodeJS.Timeout|undefined} */ let drainTimer;

    const details = () => ({
      command, args: fullArgs, result, stderr, pid: child.pid,
    });

    /** @param {'abort'|'timeout'|'callback'} reason @param {unknown} cause */
    const requestStop = (reason, cause) => {
      if (stop || settled) return;
      // A cancel that comes after dam exited changes nothing; a callback's error
      // still fails the call.
      if (exited && reason !== 'callback') return;
      stop = { reason, cause };
      if (exited) return;
      try { child.kill('SIGINT'); } catch { /* already gone */ }
      killTimer = setTimeout(() => {
        try { child.kill('SIGKILL'); } catch { /* already gone */ }
      }, graceMs);
    };

    const onAbort = () => requestStop('abort', o.signal?.reason);
    o.signal?.addEventListener('abort', onAbort, { once: true });
    if (o.timeoutMs !== undefined && o.timeoutMs !== null && o.timeoutMs > 0) {
      timeoutTimer = setTimeout(() => requestStop('timeout', undefined), o.timeoutMs);
    }

    const cleanup = () => {
      clearTimeout(timeoutTimer);
      clearTimeout(killTimer);
      clearTimeout(drainTimer);
      o.signal?.removeEventListener('abort', onAbort);
    };

    /** @param {unknown} e */
    const callbackFailed = (e) => requestStop('callback', e);

    // stdout: events and the result, one JSON object per line.
    child.stdout.setEncoding('utf8');
    const out = createInterface({ input: child.stdout, crlfDelay: Infinity });
    out.on('line', (line) => {
      if (!line.trim()) return;
      let obj;
      try { obj = JSON.parse(line); } catch { return; } // not ours: dam promises JSON only
      if (!obj || typeof obj !== 'object' || Array.isArray(obj)) return;
      const schema = obj.schema;
      if (schema === EVENT_SCHEMA) {
        // After a cancel dam's last events (run_interrupted, run_end) still come.
        if (!o.onEvent || stop?.reason === 'callback') return;
        try {
          const r = o.onEvent(withRaw(obj));
          if (r && typeof (/** @type {any} */ (r)).then === 'function') {
            /** @type {Promise<unknown>} */ (r).then(undefined, callbackFailed);
          }
        } catch (e) {
          callbackFailed(e);
        }
      } else if (schema === RESULT_SCHEMA) {
        result = withRaw(obj);
      } else if (typeof schema === 'string' && /^dam\.(result|event)\//.test(schema)) {
        unknownSchema ??= schema;
      }
    });

    // stderr: human log lines; keep the tail, and pass lines on if asked.
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => {
      stderr += chunk;
      if (stderr.length > STDERR_TAIL_CHARS * 2) stderr = stderr.slice(-STDERR_TAIL_CHARS);
    });
    if (o.onStderr) {
      const onStderr = o.onStderr;
      const errLines = createInterface({ input: child.stderr, crlfDelay: Infinity });
      errLines.on('line', (line) => {
        try { onStderr(line); } catch (e) { callbackFailed(e); }
      });
    }

    child.on('error', (e) => {
      if (child.pid !== undefined || settled) return; // a kill() failure; 'close' still comes
      settled = true;
      cleanup();
      reject(new DamError(`cannot run dam (${o.bin}): ${e.message}`, { command, args: fullArgs, cause: e }));
    });

    child.on('exit', () => {
      exited = true;
      // Normally stdout and stderr close right after; a child of dam that kept them
      // open must not hold the call forever.
      drainTimer = setTimeout(() => {
        child.stdout?.destroy();
        child.stderr?.destroy();
      }, PIPE_DRAIN_MS);
    });

    child.on('close', (code, sig) => {
      if (settled) return;
      settled = true;
      cleanup();
      if (stderr.length > STDERR_TAIL_CHARS) stderr = stderr.slice(-STDERR_TAIL_CHARS);
      const d = { ...details(), exitCode: code, signal: sig };
      if (stop?.reason === 'callback') {
        reject(stop.cause);
      } else if (stop?.reason === 'timeout') {
        reject(new DamTimeoutError(`dam ${command} timed out after ${o.timeoutMs} ms`, d));
      } else if (stop) {
        reject(new DamCancelledError(`dam ${command} was cancelled`, { ...d, cause: stop.cause }));
      } else if (unknownSchema) {
        reject(new DamProtocolError(
          `dam printed ${unknownSchema}, but this SDK speaks ${RESULT_SCHEMA} and ${EVENT_SCHEMA}: the dam is newer than the SDK`,
          { ...d, schema: unknownSchema },
        ));
      } else if (!result) {
        const how = sig ? `killed by ${sig}` : `exit ${code}`;
        const tail = lastLine(stderr);
        reject(new DamError(`dam ${command} ended without a result (${how})${tail ? `: ${tail}` : ''}`, d));
      } else {
        resolve({ result, exitCode: code, signal: sig, stderr, pid: child.pid });
      }
    });
  });
}

/** @param {{result: any, exitCode: number|null, signal: string|null, stderr: string, pid?: number}} run @param {string} command @param {string[]} args */
function commandFailed(run, command, args) {
  const r = run.result;
  return new DamError(`dam ${command} failed (exit ${r?.exit_code ?? run.exitCode}): ${failureSummary(r, run.stderr)}`, {
    command,
    args: [...args, '--output', 'json', '--events', 'jsonl'],
    exitCode: run.exitCode,
    signal: run.signal,
    result: r,
    stderr: run.stderr,
    pid: run.pid,
  });
}

/** @param {Record<string, string|undefined>|undefined} extra */
function childEnv(extra) {
  return { ...process.env, ...(extra ?? {}) };
}

/** @param {string|string[]|undefined} v @returns {string[]} */
function list(v) {
  if (v === undefined || v === null) return [];
  return Array.isArray(v) ? v.map(String) : [String(v)];
}

/**
 * Runs any dam command (the arguments after `dam`) and returns its result, whether
 * `ok` or not. Throws DamError when dam ends without a result, DamCancelledError /
 * DamTimeoutError on cancellation, DamProtocolError for an unknown schema.
 *
 * @param {string[]} args
 * @param {object} [options]
 */
export async function run(args, options = {}) {
  const o = /** @type {any} */ (options);
  const ex = await execute([...args, ...list(o.extraArgs)], {
    bin: resolveBin(o.damBin),
    cwd: o.cwd ?? process.cwd(),
    env: childEnv(o.env),
    command: o.command ?? args.filter((a) => !a.startsWith('-')).slice(0, 1).join(' '),
    onEvent: o.onEvent,
    onStderr: o.onStderr,
    signal: o.signal,
    timeoutMs: o.timeoutMs,
    graceMs: o.graceMs,
  });
  return ex.result;
}

/**
 * `dam version`: the dam version and the API schema versions it speaks.
 * @param {object} [options]
 */
export async function version(options = {}) {
  const o = /** @type {any} */ (options);
  const ex = await execute(['version', ...list(o.extraArgs)], {
    bin: resolveBin(o.damBin),
    cwd: o.cwd ?? process.cwd(),
    env: childEnv(o.env),
    command: 'version',
    onEvent: o.onEvent,
    onStderr: o.onStderr,
    signal: o.signal,
    timeoutMs: o.timeoutMs,
    graceMs: o.graceMs,
  });
  if (!ex.result.ok) throw commandFailed(ex, 'version', ['version']);
  return ex.result;
}

// ---------------------------------------------------------------------------
// Streaming: a run whose events can be iterated

/**
 * A started call: iterate its events with `for await (const ev of run)` (or
 * `run.events()`), and await `run.result` for what the method returns. Breaking out
 * of the loop does not stop dam: call `run.cancel()` for that.
 */
export class DamRun {
  /** @type {object[]} */ #queue = [];
  /** @type {(() => void)|null} */ #wake = null;
  #done = false;
  /** @type {unknown} */ #error = undefined;
  #iterated = false;
  #controller = new AbortController();

  /**
   * @param {(onEvent: (ev: any) => void, signal: AbortSignal) => Promise<any>} start
   * @param {{onEvent?: (ev: any) => unknown, signal?: AbortSignal}} [options]
   */
  constructor(start, options = {}) {
    const user = options.signal;
    const forward = () => this.#controller.abort(user?.reason);
    if (user?.aborted) forward();
    else user?.addEventListener('abort', forward, { once: true });
    const userOnEvent = options.onEvent;
    /** @param {any} ev */
    const onEvent = (ev) => {
      this.#queue.push(ev);
      this.#notify();
      return userOnEvent?.(ev);
    };
    /** The method's return value (a typed result), or its error. */
    this.result = start(onEvent, this.#controller.signal);
    this.result.then(
      () => { this.#finish(undefined); },
      (e) => { this.#finish(e); },
    ).finally(() => user?.removeEventListener('abort', forward));
  }

  /** Stops dam (SIGINT, then SIGKILL after the grace period); `result` rejects with DamCancelledError. */
  cancel(reason) {
    this.#controller.abort(reason);
  }

  #notify() {
    const wake = this.#wake;
    this.#wake = null;
    wake?.();
  }

  /** @param {unknown} error */
  #finish(error) {
    this.#done = true;
    this.#error = error;
    this.#notify();
  }

  /** The events, as they arrive; throws the call's error at the end, if it failed. */
  async *events() {
    if (this.#iterated) throw new Error('DamRun events can be iterated once');
    this.#iterated = true;
    for (;;) {
      if (this.#queue.length) {
        yield this.#queue.shift();
        continue;
      }
      if (this.#done) {
        if (this.#error !== undefined) throw this.#error;
        return;
      }
      await new Promise((r) => { this.#wake = () => r(undefined); });
    }
  }

  [Symbol.asyncIterator]() {
    return this.events();
  }
}

// ---------------------------------------------------------------------------
// Stack

const STREAMABLE = new Set([
  'plan', 'apply', 'destroy', 'refresh', 'outputs', 'stateList', 'drift', 'policyCheck', 'cost', 'test',
]);

/** One stack: its file, working directory, workspace, inputs, environment and state. */
export class Stack {
  /**
   * @param {{file?: string, dir?: string, workspace?: string, vars?: Record<string, unknown>,
   *   env?: Record<string, string|undefined>, damBin?: string, statePath?: string, graceMs?: number}} [options]
   */
  constructor(options = {}) {
    const { file, dir } = options;
    if (file !== undefined && dir === undefined) {
      // dir defaults to the stack file's directory; the file is then named from there.
      this.dir = path.dirname(path.resolve(file));
      this.file = path.basename(file);
    } else {
      this.dir = path.resolve(dir ?? '.');
      this.file = file;
    }
    this.workspace = options.workspace;
    this.vars = { ...(options.vars ?? {}) };
    this.env = { ...(options.env ?? {}) };
    this.damBin = options.damBin;
    this.statePath = options.statePath;
    this.graceMs = options.graceMs;
  }

  /** @param {string} command */
  #needFile(command) {
    if (!this.file) throw new TypeError(`Stack.${command} needs a stack file (new Stack({file}))`);
    return this.file;
  }

  /**
   * @param {string} command
   * @param {string[]} args
   * @param {any} o per-call options
   * @param {{vars?: boolean, state?: boolean, accept?: (r: any) => boolean}} how
   */
  async #call(command, args, o, how) {
    const a = [...args];
    if (how.state && this.statePath) a.push('--state', this.statePath);
    if (how.vars) {
      const vars = { ...this.vars, ...(o.vars ?? {}) };
      if (Object.keys(vars).length) a.push('--vars-json', JSON.stringify(vars));
    }
    a.push(...list(o.extraArgs));
    const env = { ...this.env };
    if (this.workspace) env.DAM_WORKSPACE = this.workspace;
    const ex = await execute(a, {
      bin: resolveBin(this.damBin),
      cwd: this.dir,
      env: childEnv(env),
      command,
      onEvent: o.onEvent,
      onStderr: o.onStderr,
      signal: o.signal,
      timeoutMs: o.timeoutMs,
      graceMs: o.graceMs ?? this.graceMs,
    });
    if (ex.result.ok || how.accept?.(ex.result)) return ex.result;
    throw commandFailed(ex, command, a);
  }

  /** `dam plan STACK --detailed-exitcode`: changes are not a failure (`ok` is true). */
  async plan(options = {}) {
    const o = /** @type {any} */ (options);
    const args = ['plan', this.#needFile('plan'), '--detailed-exitcode'];
    if (o.out) args.push('--out', o.out);
    for (const t of list(o.targets)) args.push('--target', t);
    for (const r of list(o.replace)) args.push('--replace', r);
    if (o.refresh === false) args.push('--refresh=false');
    for (const p of list(o.policy)) args.push('--policy', p);
    return this.#call('plan', args, o, { vars: true, state: true });
  }

  /** `dam apply STACK`, or `dam apply PLANFILE` (no inputs, targets or replaces then). */
  async apply(options = {}) {
    const o = /** @type {any} */ (options);
    let args;
    if (o.planFile) {
      if (o.vars || list(o.targets).length || list(o.replace).length) {
        throw new TypeError('apply({planFile}) takes no vars, targets or replace: the saved plan records them');
      }
      args = ['apply', o.planFile];
    } else {
      args = ['apply', this.#needFile('apply')];
      for (const t of list(o.targets)) args.push('--target', t);
      for (const r of list(o.replace)) args.push('--replace', r);
    }
    for (const p of list(o.policy)) args.push('--policy', p);
    return this.#call('apply', args, o, { vars: !o.planFile, state: true });
  }

  /** `dam destroy STACK`. */
  async destroy(options = {}) {
    const o = /** @type {any} */ (options);
    const args = ['destroy', this.#needFile('destroy')];
    for (const t of list(o.targets)) args.push('--target', t);
    for (const p of list(o.policy)) args.push('--policy', p);
    return this.#call('destroy', args, o, { vars: true, state: true });
  }

  /** `dam refresh STACK`. */
  async refresh(options = {}) {
    return this.#call('refresh', ['refresh', this.#needFile('refresh')], options, { vars: true, state: true });
  }

  /** `dam output [--stack NAME]`: output name -> value (sensitive ones read "<sensitive>"). */
  async outputs(options = {}) {
    const o = /** @type {any} */ (options);
    const args = ['output'];
    if (o.stackName) args.push('--stack', o.stackName);
    const r = await this.#call('output', args, o, { state: true });
    return r.outputs ?? {};
  }

  /** `dam state list`: the resources in state. */
  async stateList(options = {}) {
    return this.#call('state list', ['state', 'list'], options, { state: true });
  }

  /** `dam drift STACK`: drift is not a failure (`ok` is true, `drifted` says). */
  async drift(options = {}) {
    return this.#call('drift', ['drift', this.#needFile('drift')], options, { vars: true, state: true });
  }

  /** `dam policy check STACK --policy P...`: a denial (exit 3) returns the report. */
  async policyCheck(options = {}) {
    const o = /** @type {any} */ (options);
    const policies = list(o.policy);
    if (!policies.length) throw new TypeError('policyCheck needs at least one policy file');
    const args = ['policy', 'check', this.#needFile('policyCheck')];
    for (const p of policies) args.push('--policy', p);
    if (o.planFile) args.push('--plan', o.planFile);
    return this.#call('policy check', args, o, {
      vars: true, state: true, accept: (r) => r.exit_code === 3 && typeof r.denies === 'number',
    });
  }

  /** `dam cost STACK --prices P`: a failed gate (exit 1 with a report) returns the report. */
  async cost(options = {}) {
    const o = /** @type {any} */ (options);
    const prices = list(o.prices);
    if (!prices.length) throw new TypeError('cost needs a prices file');
    const args = ['cost', this.#needFile('cost')];
    for (const p of prices) args.push('--prices', p);
    if (o.ceiling !== undefined && o.ceiling !== null) args.push('--ceiling', String(o.ceiling));
    if (o.approved) args.push('--approved', o.approved);
    if (o.phase) args.push('--phase', o.phase);
    return this.#call('cost', args, o, {
      vars: true, state: true, accept: (r) => r.exit_code === 1 && Array.isArray(r.clouds),
    });
  }

  /** `dam test [PATH...]` in the stack's directory: failed tests return the result. */
  async test(options = {}) {
    const o = /** @type {any} */ (options);
    const args = ['test', ...list(o.paths)];
    if (o.filter) args.push('--filter', o.filter);
    if (o.allowReal) args.push('--allow-real');
    return this.#call('test', args, o, {
      accept: (r) => typeof r.passed === 'number' && Array.isArray(r.files),
    });
  }

  /**
   * Starts a method and returns a DamRun: `for await (const ev of stack.stream('apply'))`,
   * then `await run.result`.
   * @param {string} method
   * @param {any} [options]
   */
  stream(method, options = {}) {
    if (!STREAMABLE.has(method)) throw new TypeError(`Stack.stream: unknown method ${method}`);
    const { onEvent, signal, ...rest } = options;
    return new DamRun(
      (ev, sig) => /** @type {any} */ (this)[method]({ ...rest, onEvent: ev, signal: sig }),
      { onEvent, signal },
    );
  }
}

/**
 * Narrows an event to one type: `if (isEvent(ev, 'resource_op_end')) ev.duration_ms`.
 * @param {any} ev
 * @param {string} type
 */
export function isEvent(ev, type) {
  return !!ev && ev.type === type;
}
