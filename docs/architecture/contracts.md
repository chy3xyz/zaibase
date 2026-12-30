# Contracts Module

Small cross-module payload contracts shared by the app, runtime and transport
layers. The module is deliberately tiny: plain data types with no I/O.

## Module Layout

```
src/contracts/
├── root.zig              # Module exports
├── envelope.zig          # Envelope(T), EnvelopeMeta, TaskAccepted
└── capability_manifest.zig # CapabilityManifest, CapabilityGroup, CapabilityFlag
```

## Envelope

`Envelope(ResultType)` is a generic result wrapper for command, HTTP and
service boundaries. `ok` must agree with the payload: a valid success
envelope has a `result` and no `app_error`; a valid failure has an
`app_error` and no `result`.

```zig
const ExampleResult = struct {
    name: []const u8,
};
const ExampleEnvelope = zaibase.contracts.envelope.Envelope(ExampleResult);

const value = ExampleResult{ .name = "app.meta" };
const success = ExampleEnvelope.success(value, .{
    .request_id = "req_01",
    .trace_id = "trc_01",
    .duration_ms = 42,
});
try std.testing.expect(success.isValid());
```

The same types are also re-exported from the package root as `zaibase.Envelope`,
`zaibase.EnvelopeMeta`, `zaibase.TaskAccepted`, `zaibase.CapabilityGroup`,
`zaibase.CapabilityFlag` and `zaibase.CapabilityManifest`.

```zig
pub fn Envelope(comptime ResultType: type) type {
    return struct {
        ok: bool,
        result: ?ResultType = null,
        app_error: ?zaibase.core.error_model.AppError = null,
        meta: EnvelopeMeta = .{},
        // success(...), failure(...), isValid()
    };
}
```

### EnvelopeMeta

Optional correlation and diagnostics carried by every envelope:
`request_id`, `trace_id`, `duration_ms`, `task_id`, `warnings_json`
and `version`.

### TaskAccepted

Returned when an async command or task is queued:

```zig
const accepted = zaibase.contracts.envelope.TaskAccepted{
    .task_id = "task_000001",
    .state = "queued",
};
```

`accepted` defaults to `true`; `task_id` and `state` are owned/caller
provided slices.

## Capability Manifest

Describes the capabilities a runtime or adapter exposes, as groups of named
items plus boolean feature flags. Slices are borrowed; the caller owns their
lifetime.

```zig
const manifest = zaibase.contracts.capability_manifest.CapabilityManifest{
    .groups = &.{
        .{ .key = "adapters", .items = &.{ "cli", "http" } },
        .{ .key = "providers", .items = &.{"openai"} },
    },
    .flags = &.{
        .{ .key = "supportsAsyncTasks", .enabled = true },
        .{ .key = "supportsObservers", .enabled = true },
    },
};
```

`CapabilityGroup` carries `key` and `items` (default empty);
`CapabilityFlag` carries `key` and `enabled`. See
[runtime.md](runtime.md) for the capability manifest JSON helpers.
