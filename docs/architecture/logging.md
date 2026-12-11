# Logging Module

A zero-dependency structured logging subsystem built into zaibase. Replaces the external `zig-logging` package with a native implementation that integrates with zaibase conventions (observability, effects, error model).

## Overview

```
┌─────────────────────────────────────────────────────┐
│                    Your Code                         │
│  logger.info("msg", .{});                            │
│  logger.child("subsystem").warn("msg", .{});         │
└────────────────────────┬────────────────────────────┘
                         │
                         ▼
┌─────────────────────────────────────────────────────┐
│                   Logger                             │
│    ─ level filtering                                  │
│    ─ trace context injection (trace_id, span_id)      │
│    ─ subsystem routing                                │
└────────────────────────┬────────────────────────────┘
                         │
                         ▼
┌─────────────────────────────────────────────────────┐
│                   LogSink  (vtable dispatch)          │
│    ┌─────────┬──────────┬────────┬──────────────┐   │
│    │ Console │ File      │ Memory │ Multi(fanout)│   │
│    └─────────┴──────────┴────────┴──────────────┘   │
└─────────────────────────────────────────────────────┘
```

## Module Layout

```
src/core/logging/
├── root.zig          # Public API re-exports
├── level.zig         # LogLevel enum + "error" alias
├── field.zig         # LogField, LogFieldValue, field factories
├── record.zig        # LogRecord struct + LogRecordKind
├── sink.zig          # LogSink vtable interface
├── logger.zig        # Logger + SubsystemLogger
├── redact.zig        # RedactMode + secret-key detection
└── sinks/
    ├── console.zig         # Console (stderr) sink
    ├── memory.zig          # Ring-buffer in-memory sink
    ├── jsonl_file.zig      # Newline-delimited JSON file sink
    ├── trace_text_file.zig # Human-readable text file sink
    ├── rotating_file.zig   # Rotating JSONL file sink
    └── multi.zig           # Multiplexer (fan-out) sink
```

## Core Types

### LogLevel

```zig
pub const LogLevel = enum(u3) {
    trace,
    debug,
    info,
    warn,
    err,        // Use `.err` or `.@"error"`
    fatal,
    silent,     // Filters everything below this level

    pub const @"error" = LogLevel.err; // Keyword-compatible alias
    pub fn label(self: LogLevel) []const u8;
    pub fn enabled(self: LogLevel, min_level: LogLevel) bool;
};
```

### LogRecord

```zig
pub const LogRecord = struct {
    ts_unix_ms: i64,
    level: LogLevel,
    subsystem: []const u8,
    message: []const u8,
    trace_id: ?[]const u8 = null,
    span_id: ?[]const u8 = null,
    request_id: ?[]const u8 = null,
    error_code: ?[]const u8 = null,
    duration_ms: ?i64 = null,
    kind: LogRecordKind = .plain,
    fields: []const LogField = &.{},
};
```

### LogRecordKind

```zig
pub const LogRecordKind = enum {
    plain,      // General-purpose log
    request,    // HTTP/CLI request log
    method,     // Method-level trace
    summary,    // Summary trace (ME/RT/BT/ET)
    step,       // Step-level trace
};
```

### LogField

```zig
pub const LogField = struct {
    key: []const u8,
    value: LogFieldValue,
    sensitive: bool = false, // Redacted by the logger according to its RedactMode

    // Factory functions:
    pub fn string(key: []const u8, value: []const u8) LogField;
    pub fn int(key: []const u8, value: i64) LogField;
    pub fn uint(key: []const u8, value: u64) LogField;
    pub fn float(key: []const u8, value: f64) LogField;
    pub fn boolean(key: []const u8, value: bool) LogField;
    pub fn sensitiveString(key: []const u8, value: []const u8) LogField;
    pub fn sensitiveValue(key: []const u8, value: LogFieldValue) LogField;
};

pub const LogFieldValue = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    float: f64,
    boolean: bool,
    err: anyerror,
    null,
};
```

### LogSink

```zig
pub const LogSink = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        write: *const fn (ptr: *anyopaque, record: LogRecord) void,
        flush: *const fn (ptr: *anyopaque) void,
        deinit: ?*const fn (ptr: *anyopaque) void = null,
    };

    pub fn write(self: LogSink, record: LogRecord) void;
    pub fn flush(self: LogSink) void;
};
```

## Logger API

### Initialization

```zig
var sink: LogSink = ...;
var logger = Logger.init(sink, .info);
defer logger.deinit();

// With an explicit redaction policy:
var strict = Logger.initWithOptions(sink, .{
    .min_level = .info,
    .redact_mode = .strict,
});
```

### Logging Methods

```zig
// Basic logging
logger.log(.info, "subsystem", "message", &.{});
logger.logWithKind(.info, "subsystem", "message", .request, &.{});

// Convenience (empty subsystem)
logger.info("message", &.{});
logger.warn("message", &.{});
logger.err("message", &.{});

// With trace context
logger.setTraceContextProvider(provider);
```

### SubsystemLogger

```zig
// Create a scoped child logger
var sub = logger.child("http");  // subsystem = "http"
var nested = sub.child("auth");  // subsystem = "http/auth"

// Log with explicit record kind (for observability layer)
sub.logKind(.err, .request, "TRACE_REQUEST", &.{});

// Attach fields to every record of a child logger
var scoped = logger.child("http").withField(LogField.string("request_id", "r-1"));
scoped.info("handling", &.{LogField.string("path", "/health")});
```

Attached fields are inherited by nested children and prepended to the
per-call fields. At most `SubsystemLogger.max_extra_fields` (16) fields can
be attached; the rest are dropped.

## Built-in Sinks

### Console

Writes to stderr with pretty or compact formatting.

```zig
const sink = Console.init(.info, .pretty);
const ls = sink.asLogSink();
```

### Memory

Ring-buffer sink for testing. Stores up to N records.

Retained records **own** their payload: the sink copies message, subsystem and
field values, so a record stays valid after the logging call returns. This is
what makes logger-side redaction safe — a redacted record never points back
into the caller's stack frame.

```zig
var sink = Memory.init(allocator, 64);
const ls = sink.asLogSink();
const r = sink.latest();
const all = sink.drain();
```

### JsonlFile

Newline-delimited JSON output.

```zig
var sink = try JsonlFile.init(allocator, "/tmp/log.jsonl", null, io);
const ls = sink.asLogSink();
```

### TraceTextFile

Human-readable text output with timestamps, optimized for grep.

```zig
var sink = try TraceTextFile.init(allocator, .{ .path = "/tmp/trace.txt" }, io);
const ls = sink.asLogSink();
```

### RotatingFile

JSONL with size-based rotation.

```zig
var sink = try RotatingFile.init(allocator, .{
    .path = "/tmp/app.jsonl",
    .max_bytes = 8 * 1024 * 1024,
    .max_files = 3,
}, io);
const ls = sink.asLogSink();
```

### Multi

Fan-out to multiple sinks. Owns a copy of the sink slice.

```zig
const multi = try Multi.init(allocator, &.{ sink1.asLogSink(), sink2.asLogSink() });
```

## Redaction

Sensitive values are redacted by the `Logger` before a record reaches any sink,
so every sink — console, file, in-memory — sees the redacted value.

```zig
pub const RedactMode = enum {
    none,           // Log the value verbatim
    full,           // Replace the value with "[REDACTED]"
    partial_prefix, // Keep the first N characters, mask the tail
    strict,         // "full" plus detection of secret-looking keys
};
```

A field is treated as sensitive when either:

- it was created with `LogField.sensitiveString` / `LogField.sensitiveValue`, or
- the mode is `.strict` and the key looks like a secret.

Key detection is segment based (`api_key`, `user.password`, `auth-token`),
so unrelated names such as `token_count` are not masked.

```zig
var logger = Logger.initWithOptions(sink, .{ .min_level = .info, .redact_mode = .strict });

logger.info("request", &.{
    LogField.sensitiveString("project_root", "E:/secret/workspace"), // always redacted
    LogField.string("api_key", "top-secret"),                        // detected by key
    LogField.string("model", "gpt-5"),                               // logged verbatim
});
```

Notes:

- Only string payloads are replaced; numeric/boolean fields keep their value.
- A record carries at most `Logger.max_fields` (64) fields — extra fields are
  dropped rather than forwarded unredacted.
- The default redaction mode is `.strict`.

## Observability Integration

| Trace Type      | `LogRecordKind` | Sink Label          |
|-----------------|-----------------|---------------------|
| RequestTrace    | `.request`      | `TRACE_REQUEST`     |
| MethodTrace     | `.method`       | `ENTRY` / `EXIT`    |
| SummaryTrace    | `.summary`      | `TRACE_SUMMARY`     |
| StepTrace       | `.step`         | `TRACE_STEP`        |

## Sink Error Handling

All sink write/flush errors are swallowed (via `catch {}` in production sinks). This is by design: logging must never block the main code path.

## Thread Safety

The `Logger` and sink types are **not** internally synchronized. In a multithreaded application, each thread should either own its own `Logger` or use a dedicated logging thread fed via a channel.

## Zig Version Compatibility

Requires Zig 0.17.1+. The module uses `std.Io` APIs (Io.File, Io.Dir, Io.Timestamp) which were introduced in Zig 0.17. File sinks require an `std.Io` parameter for all I/O operations.

---
