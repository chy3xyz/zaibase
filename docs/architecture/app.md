# App Module

Command-layer substrate: request/authority types, a command registry and a
dispatcher that validates params, enforces authority and returns an
`Envelope`. Transport and UI wiring stay in the product layer.

## Module Layout

```
src/app/
├── root.zig             # Module exports
├── command_types.zig    # Authority, RequestSource, execution mode, requests
├── command_context.zig  # CommandContext passed to handlers
├── command_registry.zig # CommandDefinition, CommandRegistry
└── command_dispatcher.zig # CommandDispatcher, CommandSchema, envelopes
```

## Request Types

- `Authority`: `public`, `operator`, `admin`; `allows(granted, required)`
  compares the ordinal ordering (admin ≥ operator ≥ public).
- `RequestSource`: `cli`, `bridge`, `http`, `service`, `test`.
- `CommandExecutionMode`: `sync` or `async_task`.
- `CommandRequest`: `request_id`, `method`, `params` (validated fields),
  `source`, optional `trace_id`/`span_id`, `authority` (default
  `public`) and `timeout_ms`.
- `RequestContext` carries the request metadata forwarded to handlers.

```zig
const request = zaibase.app.CommandRequest{
    .request_id = "req_01",
    .method = "health.check",
    .params = &.{},
    .source = .cli,
    .authority = .public,
};
```

## Registry and Definitions

`CommandDefinition` describes a command: `id`, `method`,
`description`, minimum `authority`, `allowed_sources` (default all
sources), `execution_mode`, param `FieldDefinition` list, `handler`
(`SyncCommandHandler`), `async_handler` (`AsyncCommandHandler`) and
`user_data`.

`CommandRegistry.register` clones the definition (strings and source slice;
`params` is borrowed), rejects duplicate methods with
`error.DuplicateCommandMethod`, and `findByMethod` returns a pointer into
the registry.

```zig
fn ping(ctx: *const zaibase.app.CommandContext) anyerror![]const u8 {
    _ = ctx;
    return "{\"pong\":true}";
}

var registry = zaibase.app.CommandRegistry.init(allocator);
defer registry.deinit();
try registry.register(.{
    .id = "sys.ping",
    .method = "sys.ping",
    .handler = ping,
});
```

### CommandContext

Handlers receive a pointer to `CommandContext` with the allocator, request
context, command metadata, optional `user_data`, a child logger and the
validated params. `ctx.param(key)` returns the matching `ValidationField`
or `null`.

## Dispatcher

`CommandDispatcher` accepts optional logger, registry, task runner, observer
and event bus through `init`, `initWithRegistry`, `initWithServices` and
`initWithRuntime`.

`dispatch(request, confirm_risk)` performs:

1. look up the method in the registry (`CORE_METHOD_NOT_FOUND` when missing);
2. check `allowed_sources` and `Authority.allows` (rejects with the
   method-not-allowed mapping);
3. validate params with `Validator` in `request` mode, prefix `params`,
   strict unknown fields (`validateRequest` exposes this step directly);
4. for `sync`: build `CommandContext`, run the handler under a
   `MethodTrace` (250 ms threshold), map thrown errors through
   `core.error_model.fromInternalError`, and return a
   `CommandEnvelope.success(.{ .success_json = ... })`;
5. for `async_task`: require a task runner and `async_handler`, submit a
   `TaskJob` through `TaskRunner.submitJob` and return
   `CommandEnvelope.success(.{ .task_accepted = ... })`.

`CommandEnvelope` is `contracts.envelope.Envelope(CommandDispatchResult)`
where `CommandDispatchResult` is a tagged union of `success_json: []const u8`
and `task_accepted: TaskAccepted`. The envelope meta carries request/trace
ids, elapsed `duration_ms` and the task id for async commands. Handler
results are returned as borrowed slices: the handler must keep the returned
JSON alive for as long as the caller uses the envelope.

Observability hooks emit `command.started`, `command.completed`,
`command.failed`, `command.validation_failed` and `command.accepted`
(with request/task metadata) to the observer and event bus when configured.
