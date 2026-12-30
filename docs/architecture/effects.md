# Effects Module

Side-effect boundaries for deterministic testing and product wiring: file
system, subprocesses, environment, clock and HTTP all sit behind vtables with
native implementations supplied in `EffectsRuntime`.

## Module Layout

```
src/effects/
├── root.zig         # Module exports
├── types.zig        # Effect request/result contexts and error categories
├── fs.zig           # FileSystem vtable + NativeFileSystem
├── process_runner.zig # ProcessRunner vtable + NativeProcessRunner
├── env_provider.zig # EnvProvider + NativeEnvProvider
├── clock.zig        # Clock + NativeClock + deadline helpers
├── http_client.zig  # HttpClient + NativeHttpClient + streaming sink
└── runtime.zig      # EffectsRuntime bundles native or injected backends
```

## Effect Context Types

`EffectRequestContext` carries optional `request_id`, `trace_id` and
`timeout_ms`; `EffectResultContext` carries `status` (`success` /
`failed`) and `duration_ms`. `EffectErrorCategory` classifies failures
as `invalid_input`, `io`, `timeout`, `unavailable`, `external` or
`internal`, and `EffectErrorInfo` pairs a category with `code`,
`message` and `retriable`.

## EffectsRuntime

```zig
var runtime = zaibase.effects.EffectsRuntime.init(.{});
try runtime.file_system.makePath(".cache/demo");
```

`EffectsRuntime.init(Dependencies)` keeps native instances for all five
backends and exposes the active vtables as `process_runner`,
`file_system`, `env_provider`, `clock` and `http_client`. Any field of
`Dependencies` can be supplied to replace a backend (for example a fake
clock or a stub HTTP client); `native_http_requester` plugs a custom
transport into `NativeHttpClient`.

## FileSystem

`FileSystem` vtable methods: `readFileAlloc(allocator, path, max_bytes)`,
`writeFile(path, bytes)`, `atomicWriteFile(path, bytes)`,
`listDir(allocator, path)`, `deleteFile(path)`, `moveFile(old, new)`,
`makePath(path)`, `name()` and optional `deinit(allocator)`.

`NativeFileSystem` ("native") uses the standard library `std.Io` file
APIs: reads honour `max_bytes`; `writeFile` and `moveFile` create parent
directories; `atomicWriteFile` uses `createFileAtomic` with
`make_path = true` and `replace = true`; `listDir` returns owned
`FsEntry{ name, kind }` items (`file`, `directory`, `sym_link`,
`other`) that callers release with `FsEntry.deinit`.

## ProcessRunner

`ProcessRunRequest` fields: `argv`, optional `cwd`, `env` pairs,
`stdin`, `timeout_ms` and `max_output_bytes` (default 64 KiB).
`ProcessRunResult` owns `stdout`, `stderr`, `exit_code` and
`term_kind` (`exited`, `signal`, `stopped`, `unknown`); release it
with `deinit(allocator)`. `ProcessRunner` exposes `run`, `name` and
optional `deinit`. `shellArgv(command, out)` builds an `sh -c` argv in
the caller-provided array. `NativeProcessRunner` spawns a real child
process, injects the requested environment/cwd, enforces timeouts and reports
missing commands/non-zero exits through the returned result or error.

## EnvProvider and Clock

`EnvProvider` provides `getOptional(allocator, key)`,
`getRequired(allocator, key)`, `has(key)`, `name()` and optional
`deinit`; `NativeEnvProvider` ("native") reads the process environment.

`Clock` provides `nowUnixMs()`, `monotonicNs()`, `sleepMs(ms)`,
`name()` and optional `deinit`; `NativeClock` ("native") uses the
standard library. Helpers `deadlineAfterMs(clock, timeout_ms)` and
`deadlineExceeded(clock, deadline_ns)` perform monotonic deadline math.

## HttpClient

`HttpMethod` supports `GET` and `POST`. `HttpRequest` carries
`method`, `url`, optional `headers`, `body` and `timeout_ms`;
`HttpResponse` owns `body` and `status_code`.

- `send(allocator, request)` returns a buffered `HttpResponse`.
- `sendStream(allocator, request, sink)` delivers 2xx body bytes to
  `StreamSink.on_chunk` as they arrive and returns
  `HttpStreamStatus{ status_code }`. Non-2xx responses never reach the
  sink; their status is returned so callers can apply retry policy.
  Returning `error.StreamAborted` from `on_chunk` stops the transfer and
  surfaces `error.StreamAborted`. Clients that do not implement the optional
  `send_stream` vtable slot fall back to a buffered `send` and emit the
  whole body as one chunk. Errors are `TransportError`, `StreamAborted` or
  `OutOfMemory`.
- `NativeHttpClient.init(requester, io)` uses `std.http` when no requester
  is injected; an injected requester is buffered and delivered as one chunk
  by `sendStream`.

```zig
const NativeHttpClient = zaibase.effects.NativeHttpClient;
var native = NativeHttpClient.init(null, io);
const client = native.client();
var response = try client.send(allocator, .{
    .url = "https://example.test/health",
});
defer response.deinit(allocator);
```
