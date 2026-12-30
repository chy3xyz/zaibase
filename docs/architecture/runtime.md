# Runtime Module

Application runtime assembly: `AppContext` builds logger/observers/event bus/
task runner/command and config substrate, while `EventBus`, `TaskRunner`
and streaming helpers provide the in-process plumbing products build on.

## Module Layout

```
src/runtime/
├── root.zig              # Module exports
├── app_context.zig       # AppBootstrapConfig, AppContext
├── event_bus.zig         # RuntimeEvent, EventBatch, EventBus, MemoryEventBus
├── task_runner.zig       # TaskState, TaskJob, TaskRecord/Summary, TaskRunner
├── stream_event.zig      # renderJsonEvent
├── stream_sink.zig       # ByteSink, ArrayListSink, netStreamSink, fileSink
├── stream_body.zig       # StreamingBody, WebSocketBody contracts
└── capability_manifest.zig # renderCapabilityManifestJson helpers
```

## AppContext

`AppContext.init(allocator, io, config)` assembles the shared runtime from an
`AppBootstrapConfig` (all fields have defaults): log level, console sink
enable/style (console disabled under tests by default), optional JSONL log
file and byte cap, memory log capacity, observer log subsystem/file/byte cap
and event subscription cap. It owns:

- logger plus memory/console/file sinks;
- memory, metrics, log, optional file and multi observers;
- a `MemoryEventBus`, `TaskRunner`, `CommandRegistry`,
  `MemoryConfigStore`, `MemoryConfigChangeLog` and
  `MemoryConfigSideEffectSink`.

```zig
var app = try zaibase.runtime.AppContext.init(allocator, io, .{});
defer app.deinit();
```

Helpers: `observer()` (multi-observer adapter), `eventBus()`,
`makeDispatcher()` (command dispatcher wired with logger/registry/task
runner/observer/event bus), `makeConfigPipeline(field_definitions,
config_rules, post_write_hook)` (wired with store/change log/side effects/
observer/event bus/logger), `registerCommand(definition)` and
`deinit()` (flushes observers/logger, joins task threads and frees all
owned state).

## Event Bus

`EventBus` is a vtable around an append-only in-memory event log:

```zig
pub const RuntimeEvent = struct {
    seq: u64,
    topic: []u8,
    ts_unix_ms: i64,
    payload_json: []u8,
};
```

`publish(topic, payload_json)` clones both strings, assigns a monotonically
increasing sequence starting at 1 and returns it. `snapshot` and
`pollAfter(after_seq)` return cloned event slices owned by the caller;
`latestSeq` returns 0 when empty.

Subscriptions carry a topic filter list and a cursor: `subscribe(filters,
after_seq)` returns a subscription id (limit `max_subscriptions` default 64,
`error.SubscriptionLimitReached` when full). Filters match by prefix
(`startsWith`); an empty filter list matches all topics.
`pollSubscription(subscription_id, limit)` returns an `EventBatch{ events,
last_seq, has_more }` and advances the cursor past returned events;
`unsubscribe` removes a subscription (`error.SubscriptionNotFound`).
`MemoryEventBus` keeps events in memory until `deinit` (no automatic
eviction) and guards access with an atomic mutex.

```zig
const bus = app.eventBus();
_ = try bus.publish("app.ready", "{\"ok\":true}");
const events = try bus.snapshot(allocator);
defer {
    for (events) |*event| event.deinit(allocator);
    allocator.free(events);
}
```

## Task Runner

`TaskState` has `queued`, `running`, `succeeded`, `failed` and
`cancelled` (`asText()`, `isTerminal()`). `TaskRunner` exposes:

- `submit(command, request_id)` — creates a queued record with id
  `task_000001`-style formatting, emits `task.queued` (with optional
  observer/event bus) and returns `contracts.TaskAccepted`;
- `submitJob(command, request_id, TaskJob)` — submits and runs a vtable
  job on a spawned thread; its result JSON or failure is recorded
  automatically;
- `markRunning`, `markSucceeded`, `markSucceededWithResult`,
  `markFailed`, `cancel` — state transitions (`error.TaskNotFound`,
  `error.InvalidTaskTransition` when terminal, `cancel` emits
  `task.cancelled`);
- `snapshotById`, `snapshotByRequestId`, `latest`, `snapshot` — cloned
  owned `TaskSummary` values; `countByState`, `count`;
- `waitForCompletion(allocator, id, timeout_ms)` — polls (5 ms sleep) until
  a terminal state or `error.TaskWaitTimeout`.

`TaskSummary` fields: `id`, `command`, `request_id`, `state`,
`started_at_ms`, `finished_at_ms`, `error_code`, `result_json`.
`deinit()` joins spawned threads and frees records.

## Streaming Helpers

- `renderJsonEvent(allocator, event_name, seq, data_json)` returns
  `{"event":...,"seq":...,"data":<raw json>}` (seq omitted when 0;
  string escaping handled by the helper).
- `ByteSink.writeAll`/`flush` wraps callbacks; `ArrayListSink` records
  bytes in memory; `netStreamSink(stream)` and `fileSink(file)` adapt
  network streams/files to `ByteSink`.
- `StreamingBody` and `WebSocketBody` define callback contracts for
  streaming response bodies (WebSocket carries `accept_key`, a writer
  callback and optional client event handlers).
- `renderCapabilityManifestJson` / `writeCapabilityManifestJson` serialize
  `contracts.CapabilityManifest` for discovery endpoints.
