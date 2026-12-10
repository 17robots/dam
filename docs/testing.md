# Testing stacks (`dam test`)

`dam test` runs a stack's test files: DCF files named `*.test.dcf` that plan or apply the
stack with chosen inputs and check what comes out. Providers can be mocked, and single
resources or data sources given fixed outputs, so a test needs no cloud account, network
or plugin. A worked example is [`examples/testing`](../examples/testing/).

```bash
dam test                      # ./*.test.dcf and ./tests/*.test.dcf
dam test examples/testing     # a directory: its *.test.dcf and its tests/*.test.dcf
dam test tests/web.test.dcf   # one file
dam test --filter web --json  # only files whose path contains "web"; JSON report
```

## A test file

```dcf
//@schema $dam/test
stack = ../stack.dcf          // relative to this file
vars { env = dev }            // inputs for every run

mock_providers {
  aws {
    defaults {                // outputs per resource type, under each object's props
      vpc { vpc_id = vpc-0mock }
      ec2_instance { instance_id = i-0mock }
    }
  }
}

override_data {
  ubuntu { outputs { image_id = ami-0test } }   // never read
}

runs {
  plan_creates {
    command = plan
    assert = [
      { value = "${plan.web[0].action}", condition { in = [create] }, message = "a web server is created" },
      { value = "${data.ubuntu.image_id}", condition { regex = "ami-[0-9a-z]+" } },
    ]
  }
  apply_dev {
    vars { web_count = 2 }
    assert = [
      { value = "${output.vpc_id}", condition { in = [vpc-0mock] } },
      { value = "${output.web_ids}", condition { min_length = 2, max_length = 2 }, message = "two servers" },
      { value = "${ref.web[1].instance_type}", condition { in = [t4g.small] } },
    ]
  }
  rejects_bad_env {
    command = plan
    vars { env = staging }
    expect_error = "env must be dev or prod"
  }
}
```

| Field | Meaning |
| --- | --- |
| `stack` | The stack under test, relative to the test file. Required. |
| `vars` | Inputs for every run. |
| `mock_providers` | Providers to mock: a list of names (`[aws, tf]`), or a table of name -> `{ defaults { TYPE { ... } } }`. |
| `override_resource` | Fixed outputs for resources, by address: `web` (every instance), `"web[0]"`, `"net/subnet"`. |
| `override_data` | Fixed outputs for data sources, by name. An overridden data source is never read. |
| `runs` | The runs, in the order written. Required. |

A run takes:

| Field | Meaning |
| --- | --- |
| `command` | `apply` (the default) or `plan`. |
| `vars` | Inputs for this run, over the file's `vars`. |
| `assert` | One assertion or a list: `{ value, condition { ... }, message }`. |
| `expect_error` | The run must fail with an error this regular expression finds (anywhere in it). Its assertions are skipped. |
| `override_resource`, `override_data` | Overrides for this run, over the file's. |

`expect_error` also matches a failed [precondition or postcondition](stacks.md#preconditions-postconditions-and-checks)
(`precondition failed: <message>`), as `large_only_in_prod` does in the example; `checks`
only warn, so they never fail a run.

Inputs come from, last winning: `--vars-file`, `--var`, the file's `vars`, the run's `vars`.
Inputs the stack declares with defaults need no value.

## Assertions

`value` is a string holding one or more references; a single reference keeps its type (a
list stays a list), text with several becomes text (`"${output.host}:${output.port}"`).

| Reference | Value |
| --- | --- |
| `${output.NAME}`, `${output.NAME.KEY}` | A stack output (a key of a table output). |
| `${ref.R.ATTR}` | An attribute of a resource in the test's state (`ref.web[0].ip`, `ref.web[*].ip`). |
| `${data.D.ATTR}` | An attribute of a data source. |
| `${input.X}` | The run's input. |
| `${plan.R.action}` | What the run's plan does to `R`: `create`, `update`, `replace`, `move`, `repair`, `destroy`, or `none` (unchanged, or not in the plan). For an apply run, the plan it applied. |

`condition` takes the predicates of an input's `validation` (see
[Stacks](stacks.md#typed-inputs-and-validation)): `regex` (the whole value), `in`, `min`, `max`,
`min_length`, `max_length`, the `cidr*` and `prefix_*` predicates, `distance`, and `not { ... }`.
All must hold; on a list, value predicates apply to every element. Equality is `in = [x]`.
Operands may use `${input.NAME}`. A failed assertion prints its `message` (or the value as
written) and the value it got; a sensitive value prints as `<sensitive>`.

A plan run only plans: an object it would create or change has no known outputs yet, so an
assertion on one fails with `unknown until apply`. Assert those in an apply run.

## State and cleanup

The runs of a file share one throwaway state file under `$TMPDIR`, so a plan run after an
apply run plans against what it applied. When the file's last run ends, failed or not, dam
destroys whatever the runs applied (dependents first) and removes the state. A failed
destroy is reported as an `ERROR` of the file. Each file starts from empty state, and the
stack's own state (and `state` block) is never touched.

Resources that are not mocked are real: a `local.file` is written and then deleted, a
provider that is not mocked is started and called as by `dam apply`.

## Mocks

A mocked provider is answered inside dam; no plugin is started for it and nothing is sent
anywhere.

- **create**: the object is named `mock-<address>`; its outputs are the provider's
  `defaults` for its resource type (`ec2_instance` for `aws.ec2_instance`), then its props,
  then any override.
- **read**: the object exists and never drifts. **delete** succeeds.
- **data sources** of a mocked provider return their props over the type's defaults.

A mock knows nothing of what a real provider would compute, so give the outputs other
resources reference (`vpc_id`, `ip`, ...) as `defaults` or overrides; a missing one fails the
run with `resource 'net' has no output attribute 'id'`.

An override answers for its object whatever its provider is (even one that is not mocked).
A resource override shows in state when the run creates or updates the object; a later run
that leaves the object unchanged keeps the outputs it has.

## Output

```
tests/web.test.dcf
  PASS plan_creates (plan)
  FAIL apply_dev (apply)
       dev uses small instances (got 'm7g.large')
  PASS rejects_bad_env (plan)

2 passed, 1 failed (1 file)
```

`--json` prints one object: `{"ok", "passed", "failed", "files": [{"path", "stack", "ok",
"error", "runs": [{"name", "command", "ok", "failures": [...]}]}]}`. `dam test` exits 1 when
any run fails, a file can't run (it does not parse, its stack does not load, a provider does
not start) or its cleanup fails, and when no test file is found; 0 otherwise.

The schema `$dam/test` ([`schemas/test.schema.dcf`](../schemas/test.schema.dcf)) checks test
files in `dcf check` and the editor; `dam test` reports the same mistakes itself.
