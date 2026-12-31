# Observability Module

Operational visibility across logs, metrics and traces. Events flow through the
`Observer` vtable; traces are structured log helpers that cooperate with the
logging module's trace context.

## Module Layout

```
src/observability/
├── root.zig          # Module exports
├── observer.zig      # ObservedEvent, Observer vtable, MemoryObserver
├── multi_observer.zig# MultiObserver fan-out
├── log_observer.zig  # LogObserver (events to Logger)
├── file_observer.zig # JsonlFileObserver (events to JSONL file)
├── metrics.zig       # MetricsObserver, MetricsSnapshot
├── trace_scope.zig   # thread-local TraceScope helpers
├── request_trace.zig # RequestTrace (begin/complete)
├── step_trace.zig    # StepTrace (begin/finish)
├── method_trace.zig  # MethodTrace (begin/finishSuccess/finishError)
└── summary_trace.zig # SummaryTrace + ExceptionCategory
```

## Observer

```zig
pub const Observer = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        record: *const fn (ptr: *anyopaque, topic: []const u8, payload_json: []const u8) void,
        flush: *const fn (ptr: *anyopaque) void,
    };
};
```

`record` and `flush` return `void`; implementations swallow internal
failures (for example `JsonlFileObserver` sets `degraded = true` and bumps
`dropped_events`).

- `MemoryObserver`: stores cloned `ObservedEvent{ topic, ts_unix_ms,
  payload_json }` values in recording order, supports
  `snapshot(allocator)` (returns owned clones in insertion order) and
  `count()`.
- `MultiObserver`: fans out `record`/`flush` to a list of observers
  passed to `init`; `deinit` frees its copy.
- `LogObserver`: wraps a `*Logger` and logs each event as
  `"observer event"` in a named subsystem with `topic` and
  `payload_json` fields; `flush` flushes the logger.
- `JsonlFileObserver`: appends one JSON object per line
  (`{"topic":...,"ts":<unix ms>,"payload":<raw json>}`) by writing at the
  tracked end offset (`current_bytes`), and escapes quotes, backslashes and
  control characters in topics so every line stays valid JSON. It tracks
  `current_bytes`, `flush_count`, `dropped_events` and `degraded`.
  Calls are best-effort: write errors mark the observer degraded instead of
  propagating.

```zig
var observer = zaibase.observability.MemoryObserver.init(allocator);
defer observer.deinit();
const sink = observer.asObserver();
sink.record("task.queued", "{\"task_id\":\"task_000001\"}");
sink.flush();
```

## Metrics

`MetricsObserver` is a thread-safe observer that derives counters from
event topics. `snapshot()` returns a `MetricsSnapshot` value with counts for
commands (`command_started`, `command_completed`, `command_failed`,
`command_accepted`, `validation_failed`), request durations, config
activity (`config_changed`, validation failures, field/restart/side-effect
and hook counters), tasks (`task_queued`, `task_running`,
`task_succeeded`, `task_failed`, `task_cancelled`, active/queue
high-water marks, durations, results written), `total_events` and
`flush_count`.

## Trace Scope and Traces

`trace_scope` stores a thread-local `TraceContext` (from `core.logging`)
with `set`, `clear`, `current` and a `provider()` adapter that the
logger can query. See [logging.md](logging.md) for `TraceContext` and log
record kinds.

- **RequestTrace**: `request_trace.begin(allocator, logger, source,
  request_id, method, path_or_target, query)` generates a fresh
  16-character trace id (monotonic counter mixed with wall-clock
  nanoseconds), installs it in the trace scope and logger provider, and logs
  `Request started` under the `request` subsystem. `complete(logger,
  trace, status_code, error_code)` logs `Request completed` with duration.
  `trace.deinit()` restores the previous context/provider and frees the id.
- **StepTrace**: `begin(allocator, logger, subsystem, step, threshold_ms)`
  and `finish(error_code)` emit started/completed logs (warning when a
  threshold is exceeded or an error occurred). `finish` is idempotent;
  `deinit` releases owned strings.
- **MethodTrace**: `begin(allocator, logger, method_name, params_summary,
  threshold_ms)` logs a debug `ENTRY` record under `method`;
  `finishSuccess(result_summary, is_async)` logs `EXIT` (debug/info/warn)
  and `finishError(exception_type, error_code, is_async)` logs an `ERROR`
  warn record. Both are idempotent and record `duration_ms`,
  `beyond_threshold`, sync/async type and optional error code.
- **SummaryTrace**: `begin(allocator, logger, method_name, threshold_ms)`
  with `finishSuccess()` / `finishError(category)` emits a
  `TRACE_SUMMARY` record under `summary` with `method`, `rt`
  (duration), `bt` (beyond threshold) and `et` (exception code).
  `ExceptionCategory` maps `none/validation/business/auth/system` to
  `N/V/B/A/S`; `system` logs at error level, other failures or slow runs
  at warn, otherwise info.

```zig
var trace = try zaibase.observability.StepTrace.begin(
    allocator, &logger, "workflow", "run", 100,
);
defer trace.deinit();
trace.finish(null);
```
