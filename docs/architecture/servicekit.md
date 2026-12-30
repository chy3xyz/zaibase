# Service Kit Module

Lifecycle abstraction for long-running components: a small `Service` vtable,
health report types and a `ServiceManager` that starts/stops registered
services and aggregates their health.

## Module Layout

```
src/servicekit/
├── root.zig    # Module exports
├── service.zig # Service vtable + NativeEchoService
├── health.zig  # ServiceHealth, HealthReport, ManagerHealth
└── manager.zig # ServiceManager
```

## Service Interface

```zig
pub const Service = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        name: *const fn (ptr: *anyopaque) []const u8,
        start: *const fn (ptr: *anyopaque) StartError!void,
        stop: *const fn (ptr: *anyopaque) void,
        health: *const fn (ptr: *anyopaque) HealthReport,
        destroy: ?*const fn (ptr: *anyopaque, std.mem.Allocator) void = null,
    };

    pub const StartError = error{
        AlreadyStarted,
        StartFailed,
        DependencyMissing,
    } || std.mem.Allocator.Error;
};
```

Methods: `name()`, `start()`, `stop()`, `health()` and `destroy(allocator)`
(no-op when the vtable leaves `destroy` null).

### NativeEchoService

A minimal implementation for wiring tests: name `"echo"`, reports
`healthy` with message `"EchoService operational"`, records
`started_at_ms` on start, returns `error.AlreadyStarted` on a second start,
and exposes `isRunning()` for tests.

```zig
var native = zaibase.servicekit.NativeEchoService.init();
var svc = native.service();
try svc.start();
defer svc.stop();
```

## Health Types

`ServiceHealth` values are `unknown`, `healthy`, `degraded` and
`unhealthy`: `asText()` returns the lowercase name and `isOperational()`
is true for `healthy` and `degraded`.

`HealthReport` contains `service_name`, `status`, `message` and optional
`last_error` / `last_change_ms`. `ManagerHealth` carries
`overall: ServiceHealth` and `services: []HealthReport`, with
`allHealthy()` (true when `overall == .healthy`) and `unhealthyCount()`
(counting reports that are not operational).

## ServiceManager

```zig
var manager = zaibase.servicekit.ServiceManager.init(allocator);
defer manager.deinit();
try manager.register(svc);
try manager.startAll();
```

- `register(svc)` clones the service name and rejects duplicates with
  `error.AlreadyRegistered`.
- `startAll()` starts services in registration order. On the first start
  failure it marks `overall_health = .unhealthy`, leaves `started = false`
  and returns the error without starting later services.
- `stopAll()` stops every registered service in reverse registration order
  (it calls `stop` on all entries regardless of whether they started) and
  clears `started`.
- `findByName(name)` returns a `Service` value (or `null`).
- `health()` computes the worst status across registered service health
  reports (`unhealthy` dominates `degraded`, which dominates `healthy`)
  and returns it in `overall`. The returned `services` slice is currently
  empty; per-service reports are not materialised yet.
- `deinit()` calls `stopAll()`, invokes each service's `destroy` hook when
  present, and frees owned names.
- `ServiceManagerConfig` currently exposes `max_services = 32` as a
  reserved setting; `ServiceManager.init` does not take a config yet and no
  registration cap is enforced.
