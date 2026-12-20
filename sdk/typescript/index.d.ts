// Type declarations for @17robots/dam (src/index.js). Field names are dam's wire
// names (snake_case): results and events are the objects dam printed.

export declare const RESULT_SCHEMA: 'dam.result/v1';
export declare const EVENT_SCHEMA: 'dam.event/v1';
export declare const DEFAULT_GRACE_MS: number;
export declare const STDERR_TAIL_CHARS: number;

// ---------------------------------------------------------------------------
// Results: dam.result/v1

export type Severity = 'error' | 'warning' | 'info' | (string & {});

export interface Diagnostic {
  severity: Severity;
  message: string;
  /** The resource the message names, when it names one. */
  address?: string;
}

/** Every result has these; `raw` is the object dam printed (fields the SDK does not model too). */
export interface ResultEnvelope {
  schema: 'dam.result/v1';
  command: string;
  /** The command did what was asked (exit 0, or 2 for changes / drift). */
  ok: boolean;
  exit_code: number;
  dam_version: string;
  duration_ms: number;
  diagnostics: Diagnostic[];
  /** The policy report, when the command ran with `--policy`. */
  policy?: PolicyReport;
  /** Set when SIGINT or SIGTERM stopped the command (exit 130 or 143). */
  interrupted?: Interrupted;
  readonly raw: Record<string, unknown>;
  [field: string]: unknown;
}

export type InterruptSignal = 'SIGINT' | 'SIGTERM' | (string & {});

export interface Interrupted {
  signal: InterruptSignal;
  /** A second signal, or the end of dam's grace, stopped it before the operations in flight finished. */
  forced: boolean;
}

export type PlannedAction =
  | 'create' | 'update' | 'replace' | 'move' | 'repair' | 'destroy' | 'none' | (string & {});

export interface PlannedResource {
  address: string;
  kind: string;
  action: PlannedAction;
  summary: string;
  unknown_values: boolean;
  sensitive: boolean;
  /** The lines dam's text plan shows (sensitive values read `<sensitive>`). */
  diffs: string[];
}

export interface VersionResult extends ResultEnvelope {
  version: string;
  api: { result: string[]; event: string[] };
}

export interface PlanResult extends ResultEnvelope {
  stack: string;
  create: number;
  update: number;
  move: number;
  drift: number;
  destroy: number;
  unchanged: number;
  has_changes: boolean;
  refreshed: boolean;
  destroy_plan?: boolean;
  /** The `out` file, or "". */
  plan_file: string;
  resources: PlannedResource[];
  /** Failing `checks`. */
  warnings?: string[];
  snapshot?: boolean;
  snapshot_serial?: number;
  snapshot_digest?: string;
}

export type OutputValues = Record<string, unknown>;

export interface ApplyResult extends ResultEnvelope {
  stack: string;
  run_id: number;
  created: number;
  updated: number;
  destroyed: number;
  /** The saved plan applied, or "". */
  plan_file: string;
  resources: PlannedResource[];
  /** Output name -> value; sensitive ones read "<sensitive>". */
  outputs: OutputValues;
  warnings?: string[];
}

export interface DestroyResult extends ResultEnvelope {
  stack: string;
  run_id: number;
  destroyed: number;
}

export interface RefreshResult extends ResultEnvelope {
  stack: string;
  checked: number;
  drifted: number;
  missing: number;
}

export interface DriftResult extends ResultEnvelope {
  stack: string;
  drifted: boolean;
  drift_count: number;
  create: number;
  update: number;
  destroy: number;
  unchanged: number;
  resources: PlannedResource[];
}

export interface OutputItem {
  stack: string;
  name: string;
  value: unknown;
  sensitive: boolean;
}

export interface OutputResult extends ResultEnvelope {
  outputs: OutputValues;
  items: OutputItem[];
}

export interface StateResource {
  address: string;
  kind: string;
  status: string;
  provider_id: string;
  props_hash: string;
  stack: string;
}

export interface StateListResult extends ResultEnvelope {
  resources: StateResource[];
}

export interface PolicyViolation {
  rule: string;
  severity: 'deny' | 'warn' | (string & {});
  stack: string;
  address: string;
  kind: string;
  message: string;
  [field: string]: unknown;
}

/** The policy report (`policy check`, and `policy` on a command run with `--policy`). */
export interface PolicyReport {
  ok: boolean;
  stack: string;
  checked_resources: number;
  checked_rules: number;
  denies: number;
  warns: number;
  plan_checked: boolean;
  checked_changes: number;
  change_rules_skipped: number;
  violations: PolicyViolation[];
  [field: string]: unknown;
}

export interface PolicyCheckResult extends ResultEnvelope, PolicyReport {
  stack: string;
}

export interface CostAmounts {
  current: number | null;
  planned: number | null;
  delta: number | null;
  limit: number | null;
}

export interface CostCloud extends CostAmounts {
  cloud: string;
  active: boolean;
  ok: boolean;
  [field: string]: unknown;
}

export interface CostResource {
  stack: string;
  address: string;
  kind: string;
  cloud: string;
  current: number | null;
  planned: number | null;
  basis: string;
  status: string;
  error: string;
  [field: string]: unknown;
}

/** The cost report (`cost`, and `report` on `cost_result` events). */
export interface CostReport {
  ok: boolean;
  currency: string;
  limit_source?: string;
  phase?: string;
  /** The stack names priced. */
  stacks: string[];
  total: CostAmounts;
  clouds: CostCloud[];
  resources: CostResource[];
  /** Why the gate failed, when it did. */
  problems: string[];
  [field: string]: unknown;
}

export interface CostResult extends ResultEnvelope, CostReport {
  currency: string;
}

export interface TestRun {
  name: string;
  command: string;
  ok: boolean;
  failures: string[];
}

export interface TestFile {
  path: string;
  stack: string;
  ok: boolean;
  error: string;
  runs: TestRun[];
  kept_dir?: string;
  retry?: string;
  leaked?: string[];
}

export interface TestResult extends ResultEnvelope {
  passed: number;
  failed: number;
  files: TestFile[];
}

/** Any result (from `run()`). */
export type DamResult = ResultEnvelope;

// ---------------------------------------------------------------------------
// Events: dam.event/v1

export interface EventBase {
  schema: 'dam.event/v1';
  /** 1, 2, 3, ... in the order written. */
  seq: number;
  /** UTC, seconds: 2026-12-10T20:08:49Z. */
  time: string;
  elapsed_ms: number;
  type: string;
  /** The object dam printed. */
  readonly raw: Record<string, unknown>;
}

export type ResourceOp = 'create' | 'update' | 'replace' | 'delete' | (string & {});

export interface RunStartEvent extends EventBase {
  type: 'run_start';
  command: string;
  dam_version: string;
}

export interface RunEndEvent extends EventBase {
  type: 'run_end';
  command: string;
  ok: boolean;
  exit_code: number;
  duration_ms: number;
}

export interface ResourcePlannedEvent extends EventBase, PlannedResource {
  type: 'resource_planned';
  stack: string;
}

export interface CheckWarningEvent extends EventBase {
  type: 'check_warning';
  stack: string;
  message: string;
}

export interface SummaryEvent extends EventBase {
  type: 'summary';
  stack?: string;
  phase: 'plan' | 'drift' | 'apply' | 'applied' | 'refresh' | 'destroy' | 'interrupted' | (string & {});
  run_id?: number;
  created?: number;
  updated?: number;
  destroyed?: number;
  checked?: number;
  drifted?: number;
  missing?: number;
  create?: number;
  update?: number;
  move?: number;
  drift?: number;
  destroy?: number;
  unchanged?: number;
  has_changes?: boolean;
}

export interface ResourceOpStartEvent extends EventBase {
  type: 'resource_op_start';
  stack: string;
  address: string;
  kind: string;
  op: ResourceOp;
}

export interface ResourceOpProgressEvent extends EventBase {
  type: 'resource_op_progress';
  stack: string;
  address: string;
  kind: string;
  op: ResourceOp;
  message: string;
}

export interface ResourceOpEndEvent extends EventBase {
  type: 'resource_op_end';
  stack: string;
  address: string;
  kind: string;
  op: ResourceOp;
  ok: boolean;
  duration_ms: number;
  provider_id?: string;
  error?: string;
}

export interface DiagnosticEvent extends EventBase {
  type: 'diagnostic';
  severity: Severity;
  message: string;
  address?: string;
}

export interface PolicyResultEvent extends EventBase {
  type: 'policy_result';
  report: PolicyReport;
}

export interface CostResultEvent extends EventBase {
  type: 'cost_result';
  report: CostReport;
}

export interface OutputsEvent extends EventBase {
  type: 'outputs';
  stack: string;
  outputs: OutputValues;
}

export interface TestResultEvent extends EventBase {
  type: 'test_result';
  file: string;
  ok: boolean;
  run?: string;
  command?: string;
  failures?: string[];
  error?: string;
}

export interface RunInterruptedEvent extends EventBase {
  type: 'run_interrupted';
  signal: InterruptSignal;
  /** stopping: the operations in flight get `grace_ms` to finish; forced: dam stops at once. */
  stage: 'stopping' | 'forced' | (string & {});
  grace_ms?: number;
}

/** The event types this SDK models, by `type`. */
export interface EventMap {
  run_start: RunStartEvent;
  run_end: RunEndEvent;
  resource_planned: ResourcePlannedEvent;
  check_warning: CheckWarningEvent;
  summary: SummaryEvent;
  resource_op_start: ResourceOpStartEvent;
  resource_op_progress: ResourceOpProgressEvent;
  resource_op_end: ResourceOpEndEvent;
  diagnostic: DiagnosticEvent;
  policy_result: PolicyResultEvent;
  cost_result: CostResultEvent;
  outputs: OutputsEvent;
  test_result: TestResultEvent;
  run_interrupted: RunInterruptedEvent;
}

/**
 * An event. Narrow it with `isEvent(ev, 'resource_op_end')`; a newer dam may send
 * types (and fields) this SDK does not know.
 */
export type DamEvent = EventBase & { [field: string]: unknown };

/** True when `ev.type === type`, narrowing `ev` to that event's type. */
export declare function isEvent<T extends keyof EventMap>(ev: DamEvent, type: T): ev is DamEvent & EventMap[T];

// ---------------------------------------------------------------------------
// Errors

export interface DamErrorDetails {
  command?: string;
  args?: string[];
  exitCode?: number | null;
  signal?: string | null;
  result?: DamResult | null;
  stderr?: string;
  pid?: number;
  cause?: unknown;
}

/** A command failed (`ok` false), ended without a result, or could not start. */
export declare class DamError extends Error {
  constructor(message: string, details?: DamErrorDetails);
  /** `plan`, `state list`, ... */
  command: string;
  /** The arguments dam ran with (after the binary). */
  args: string[];
  /** null when dam was killed by a signal or never started. */
  exitCode: number | null;
  signal: string | null;
  /** The result, when dam printed one. */
  result: DamResult | null;
  /** The result's diagnostics ([] without a result). */
  diagnostics: Diagnostic[];
  /** The last 64 KiB of dam's stderr. */
  stderr: string;
  pid: number | undefined;
}

/**
 * Cancelled by an AbortSignal or `DamRun.cancel()`. `result` is dam's result
 * (`interrupted` set, exit 130) when it stopped cleanly, null when it was killed.
 */
export declare class DamCancelledError extends DamError {
  constructor(message: string, details?: DamErrorDetails & { reason?: 'abort' | 'timeout' });
  reason: 'abort' | 'timeout';
}

/** Ran past its `timeoutMs`. */
export declare class DamTimeoutError extends DamCancelledError {
  reason: 'timeout';
}

/** dam printed a schema this SDK does not speak (e.g. dam.result/v2: a newer dam). */
export declare class DamProtocolError extends DamError {
  constructor(message: string, details?: DamErrorDetails & { schema?: string });
  schema: string;
}

// ---------------------------------------------------------------------------
// Options

/** Options every call takes. */
export interface CallOptions {
  /** Called with each event as dam writes it. Throwing (or rejecting) cancels the call with that error. */
  onEvent?: (event: DamEvent) => unknown;
  /** Called with each line dam writes to stderr (human log lines). */
  onStderr?: (line: string) => unknown;
  /** Cancels the call: SIGINT, then SIGKILL after `graceMs`; the call rejects with DamCancelledError. */
  signal?: AbortSignal;
  /** Cancels the call after this many milliseconds (DamTimeoutError). */
  timeoutMs?: number;
  /**
   * Time between SIGINT and SIGKILL on cancellation (default 10 000). Unless the
   * environment sets them, dam gets `DAM_INTERRUPT_GRACE` and
   * `DAM_INTERRUPT_CLEANUP_GRACE` as this less 6 s, in seconds, so it stops (a
   * cancelled `dam test` its cleanup too) before SIGKILL; what a test's cleanup had
   * not destroyed by then is left behind, so give a test a grace long enough for its
   * teardown.
   */
  graceMs?: number;
  /** Arguments added after the SDK's own. */
  extraArgs?: string[];
}

/** Calls that take inputs: merged over the Stack's `vars` and sent as `--vars-json`. */
export interface VarsOptions {
  vars?: Record<string, unknown>;
}

export interface PlanOptions extends CallOptions, VarsOptions {
  /** Save the plan (`--out`), for `apply({planFile})`. */
  out?: string;
  targets?: string[];
  replace?: string[];
  /** false: `--refresh=false` (diff against state alone). */
  refresh?: boolean;
  policy?: string | string[];
}

export interface ApplyOptions extends CallOptions, VarsOptions {
  /** Apply a saved plan (no vars, targets or replace with it). */
  planFile?: string;
  targets?: string[];
  replace?: string[];
  policy?: string | string[];
}

export interface DestroyOptions extends CallOptions, VarsOptions {
  targets?: string[];
  policy?: string | string[];
}

export interface RefreshOptions extends CallOptions, VarsOptions {}
export interface DriftOptions extends CallOptions, VarsOptions {}

export interface OutputsOptions extends CallOptions {
  /** `--stack NAME`: one stack's outputs. */
  stackName?: string;
}

export interface StateListOptions extends CallOptions {}

export interface PolicyCheckOptions extends CallOptions, VarsOptions {
  policy: string | string[];
  /** `--plan`: check change rules against a saved plan. */
  planFile?: string;
}

export interface CostOptions extends CallOptions, VarsOptions {
  prices: string | string[];
  /** `--ceiling N`, `--ceiling CLOUD=N`, array of ceilings, or cloud -> limit map. */
  ceiling?: number | string | Array<number | string> | Record<string, number>;
  approved?: string;
  phase?: string;
  /** `--max-ceiling N`. */
  maxCeiling?: number | string;
  /** `--plan FILE`: price a saved plan. */
  planFile?: string;
}

export interface TestOptions extends CallOptions {
  paths?: string[];
  filter?: string;
  allowReal?: boolean;
}

export interface StackOptions {
  /** The stack file; relative to `dir` when `dir` is given. */
  file?: string;
  /** The working directory (where `.dam/` lives); default: the stack file's directory, else the current one. */
  dir?: string;
  /** Sets `DAM_WORKSPACE` for every call. */
  workspace?: string;
  /** Inputs, sent as `--vars-json`. */
  vars?: Record<string, unknown>;
  /** Added to the parent's environment. */
  env?: Record<string, string | undefined>;
  /** The dam binary: else `DAM_BIN`, else `dam` on PATH. */
  damBin?: string;
  /** `--state PATH`. */
  statePath?: string;
  /** Default time between SIGINT and SIGKILL on cancellation. */
  graceMs?: number;
}

export interface RunOptions extends CallOptions {
  damBin?: string;
  /** Working directory (default: the current one). */
  cwd?: string;
  /** Added to the parent's environment. */
  env?: Record<string, string | undefined>;
  /** The command name errors use (default: the leading command words). */
  command?: string;
}

// ---------------------------------------------------------------------------
// The API

/** `dam version`: the dam version and the API schema versions it speaks. */
export declare function version(options?: RunOptions): Promise<VersionResult>;

/** Runs `dam ARGS... --output json --events jsonl` and returns the result, `ok` or not. */
export declare function run(args: string[], options?: RunOptions): Promise<DamResult>;

/** The method name -> [options, result] of what `Stack.stream` can start. */
export interface StackMethods {
  plan: [PlanOptions, PlanResult];
  apply: [ApplyOptions, ApplyResult];
  destroy: [DestroyOptions, DestroyResult];
  refresh: [RefreshOptions, RefreshResult];
  output: [OutputsOptions, OutputResult];
  outputs: [OutputsOptions, OutputValues];
  stateList: [StateListOptions, StateListResult];
  drift: [DriftOptions, DriftResult];
  policyCheck: [PolicyCheckOptions, PolicyCheckResult];
  cost: [CostOptions, CostResult];
  test: [TestOptions, TestResult];
}

/** A started call whose events can be iterated as they arrive. */
export declare class DamRun<R> implements AsyncIterable<DamEvent> {
  private constructor();
  /** What the method returns, or its error. */
  readonly result: Promise<R>;
  /** Stops dam (SIGINT, then SIGKILL); `result` rejects with DamCancelledError. */
  cancel(reason?: unknown): void;
  /** The events; throws the call's error at the end when it failed. Iterate once. */
  events(): AsyncGenerator<DamEvent, void, undefined>;
  [Symbol.asyncIterator](): AsyncGenerator<DamEvent, void, undefined>;
}

export declare class Stack {
  constructor(options?: StackOptions);
  /** Absolute working directory. */
  readonly dir: string;
  /** The stack file as passed to dam (relative to `dir`). */
  readonly file: string | undefined;
  workspace: string | undefined;
  vars: Record<string, unknown>;
  env: Record<string, string | undefined>;
  damBin: string | undefined;
  statePath: string | undefined;
  graceMs: number | undefined;

  /** `dam plan --detailed-exitcode`: changes are `ok` (exit 2). */
  plan(options?: PlanOptions): Promise<PlanResult>;
  /** `dam apply STACK` or `dam apply PLANFILE`. */
  apply(options?: ApplyOptions): Promise<ApplyResult>;
  destroy(options?: DestroyOptions): Promise<DestroyResult>;
  refresh(options?: RefreshOptions): Promise<RefreshResult>;
  /** `dam output`: the whole result (`outputs` and `items`). */
  output(options?: OutputsOptions): Promise<OutputResult>;
  /** `dam output`: name -> value; sensitive ones read "<sensitive>". */
  outputs(options?: OutputsOptions): Promise<OutputValues>;
  stateList(options?: StateListOptions): Promise<StateListResult>;
  /** Drift is `ok` (exit 2, `drifted` true). */
  drift(options?: DriftOptions): Promise<DriftResult>;
  /** A denial (exit 3) returns the report with `ok` false. */
  policyCheck(options: PolicyCheckOptions): Promise<PolicyCheckResult>;
  /** A failed gate (exit 1 with a report) returns the report with `ok` false. */
  cost(options: CostOptions): Promise<CostResult>;
  /** Failed tests return the result with `ok` false. */
  test(options?: TestOptions): Promise<TestResult>;
  /** Starts a method; iterate the returned run for its events, await `run.result`. */
  stream<M extends keyof StackMethods>(method: M, options?: StackMethods[M][0]): DamRun<StackMethods[M][1]>;
}
