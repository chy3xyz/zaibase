# Workflow

Workflow steps, state machine, failure isolation and checkpoint-based resume.

The module provides **mechanics only**: what each step does and how failures
and progress are recorded. Scheduling products, UI and durable queues stay in
the product layer (see `VNEXT_GROWTH_RULES.md`).

## Module Layout

```
src/workflow/
├── root.zig             # Public API re-exports
├── definition.zig       # WorkflowDefinition
├── step_types.zig       # Command / Shell / EmitEvent / Retry steps
├── state.zig            # WorkflowStatus, WorkflowRunResult, StepFailure
├── checkpoint.zig       # WorkflowCheckpoint + checkpoint stores
└── runner.zig           # WorkflowRunner: execution, failure isolation, resume
```

## Steps

| Step | Fields | Output |
|------|--------|--------|
| `command` | `method`, `params` | dispatches through the app `CommandDispatcher`; handler JSON becomes the step output |
| `shell` | `argv`, `cwd?` | runs via `effects.process_runner`; stdout becomes the output; non-zero exit fails the step |
| `emit_event` | `topic`, `payload_json` | publishes on the runtime event bus; does not change the last output |
| `retry` | `attempts`, `delay_ms?`, `target` (command or shell) | retries the target; returns the last error when every attempt fails |

```zig
const steps = [_]WorkflowStep{
    .{ .command = .{ .method = "demo.prepare" } },
    .{ .retry = .{ .attempts = 3, .delay_ms = 50, .target = .{ .command = .{ .method = "demo.flaky" } } } },
    .{ .emit_event = .{ .topic = "demo.done", .payload_json = "{\"ok\":true}" } },
};
var runner = WorkflowRunner.init(allocator, dispatcher, &effects_runtime, logger, event_bus, task_runner);
var result = try runner.run(.{ .id = "workflow.demo", .steps = steps[0..] });
defer result.deinit(allocator);
```

`submit` schedules a workflow on the configured `TaskRunner` and returns a
`TaskAccepted`.

## Statuses

| Status | Meaning |
|--------|---------|
| `idle` / `running` | initial / in-flight markers |
| `succeeded` | every step completed |
| `partial_succeeded` | `continue_on_error` was set and at least one step failed; `failed` lists the failed steps |
| `failed` | the run aborted (or an error escaped) |

## Failure Isolation

By default the first failing step aborts the run
(`WorkflowRunError.WorkflowStepFailed`). Setting `continue_on_error` on the
definition turns failures into a ledger:

```zig
var result = try runner.run(.{
    .id = "workflow.tolerant",
    .continue_on_error = true,
    .steps = steps[0..],
});
```

- Each failed step is appended to `result.failed` as a `StepFailure{ index, error_name }`.
- The run finishes with `partial_succeeded` when the ledger is non-empty.
- `last_output_json` still holds the output of the last successful step.
- On the abort path all owned outputs and partially built ledgers are released
  (verified by the leak-checking test suite).

## Persistence (Checkpoint & Resume)

`WorkflowCheckpoint` captures how far a run got: `workflow_id`,
`next_step_index`, `completed_steps`, `total_steps`, `definition_hash`,
`last_output_json` and `updated_at_unix_ms`. `definition_hash` is
`WorkflowDefinition.fingerprint()` (a deterministic 64-bit hash of the id,
`continue_on_error` and every step's executable fields: method, params, argv,
cwd, topic, payload, attempts, delay), stored as a 16-digit hex string. Two
stores ship with the module:

| Store | Behaviour |
|-------|-----------|
| `MemoryCheckpointStore` | in-process; useful for tests and same-process retries |
| `FileCheckpointStore` | one JSON file per workflow under `dir_path` (file name is `workflow-<fnv64>.json`, so arbitrary workflow ids cannot escape the directory) |

Attach a store to the runner:

```zig
var store = FileCheckpointStore.init(allocator, io, ".cache/zaibase/checkpoints");
defer store.deinit();
runner.setCheckpointStore(store.store());
```

When a store is configured:

1. `run` loads a checkpoint for `workflow.id`. It resumes at
   `next_step_index` (restoring `completed_steps` and `last_output_json`) only
   when `definition_hash` matches the current definition's fingerprint, the
   `total_steps` matches and `next_step_index <= steps.len`. A checkpoint for a
   changed definition — or a legacy one without a fingerprint (hash 0) — is
   cleared and the run starts at step 0.
2. After every step the runner persists `next_step_index = index + 1`.
3. When the run finishes (`succeeded` / `partial_succeeded`), the checkpoint is
   cleared. A cleared or stale checkpoint is harmless: the next run either
   starts from zero or immediately finishes at `steps.len`.
4. When a run aborts on a failing step, the checkpoint from the previous
   successful step stays on disk; the next run retries the failed step instead
   of repeating completed work.

`examples/workflow_persistence_demo.zig` demonstrates the loop: the first run
fails at step 1 and prints the stored checkpoint, the second run resumes and
finishes with step 0 executed only once.

> Definition changes: changing any executable field (step method, params,
> argv, cwd, event payload, retry attempts, or `continue_on_error`) changes the
> fingerprint and restarts the run from step 0 instead of resuming into a
> mismatched definition. Descriptive metadata such as `description` is not
> hashed. Old checkpoints written before fingerprints existed parse with hash
> 0 and are treated as stale.

## Error Sets

| Type | Errors |
|------|--------|
| `WorkflowRunError` | `WorkflowStepFailed`, `WorkflowRetryExhausted`, `EventBusNotConfigured`, `WorkflowEventPublishFailed`, `WorkflowObservabilityFailed`, `WorkflowCheckpointFailed`, `std.mem.Allocator.Error` |
| `WorkflowSubmitError` | `TaskRunnerNotConfigured`, `TaskSubmitFailed`, `std.mem.Allocator.Error` |
| `CheckpointError` | `InvalidCheckpoint`, `StorageFailure`, `std.mem.Allocator.Error` |

## Observability

- Events on the runtime event bus: `workflow.started`, `workflow.completed`.
- With a logger configured, the runner emits a `MethodTrace` and `SummaryTrace`
  (see `examples/workflow_observability_demo.zig`).

## Examples

- `examples/workflow_observability_demo.zig` — traces around a workflow run
- `examples/workflow_persistence_demo.zig` — checkpoint resume
