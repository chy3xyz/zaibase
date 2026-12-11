//! Logger — the primary API for emitting structured log records.

const std = @import("std");
const LogLevel = @import("level.zig").LogLevel;
const LogField = @import("field.zig").LogField;
const RedactMode = @import("redact.zig").RedactMode;
const LogRecord = @import("record.zig").LogRecord;
const LogRecordKind = @import("record.zig").LogRecordKind;
const LogSink = @import("sink.zig").LogSink;

/// Provides trace context (trace_id, span_id, request_id) to log records.
pub const TraceContext = struct {
    trace_id: ?[]const u8 = null,
    span_id: ?[]const u8 = null,
    request_id: ?[]const u8 = null,
};

/// Thread-local provider for trace context.
pub const TraceContextProvider = struct {
    ptr: *anyopaque,
    get_fn: *const fn (ptr: *anyopaque) ?TraceContext,

    pub fn get(self: TraceContextProvider) ?TraceContext {
        return self.get_fn(self.ptr);
    }

    pub fn getCurrent(self: TraceContextProvider) TraceContext {
        return self.get() orelse .{};
    }

    pub const current = getCurrent;
};

/// Logger options for construction.
pub const LoggerOptions = struct {
    min_level: LogLevel = .info,
    /// Redaction policy applied to sensitive fields before they reach a sink.
    redact_mode: RedactMode = .strict,
};

/// The core logger. Owns a sink reference and a minimum level filter.
pub const Logger = struct {
    sink: LogSink,
    min_level: LogLevel,
    redact_mode: RedactMode = .strict,
    trace_context_provider: ?TraceContextProvider = null,

    const Self = @This();

    /// Maximum number of fields carried by a single log record.
    pub const max_fields: usize = 64;
    /// Scratch size used to compose partially masked values.
    pub const max_mask_bytes: usize = 512;

    pub fn init(sink: LogSink, min_level: LogLevel) Self {
        return .{ .sink = sink, .min_level = min_level };
    }

    /// Build a logger with explicit options (level filter + redaction policy).
    pub fn initWithOptions(sink: LogSink, options: LoggerOptions) Self {
        return .{
            .sink = sink,
            .min_level = options.min_level,
            .redact_mode = options.redact_mode,
        };
    }

    pub fn deinit(self: *Self) void {
        self.sink.flush();
    }

    pub fn flush(self: *Self) void {
        self.sink.flush();
    }

    /// Create a child subsystem logger that prepends a subsystem prefix.
    pub fn child(self: *Self, subsystem: []const u8) SubsystemLogger {
        return .{ .logger = self, .subsystem = subsystem };
    }

    /// Log at a specific level with message and optional fields.
    pub fn log(self: *Self, level: LogLevel, subsystem: []const u8, message: []const u8, fields: []const LogField) void {
        self.logWithKind(level, subsystem, message, .plain, fields);
    }

    /// Log with an explicit record kind.
    pub fn logWithKind(self: *Self, level: LogLevel, subsystem: []const u8, message: []const u8, kind: LogRecordKind, fields: []const LogField) void {
        if (!level.enabled(self.min_level)) return;

        const ts = blk: {
            const io = std.Io.Threaded.global_single_threaded.*.io();
            break :blk std.Io.Timestamp.now(io, .real).toMilliseconds();
        };

        var trace_id: ?[]const u8 = null;
        var span_id: ?[]const u8 = null;
        var request_id: ?[]const u8 = null;
        if (self.trace_context_provider) |p| {
            if (p.get()) |ctx| {
                trace_id = ctx.trace_id;
                span_id = ctx.span_id;
                request_id = ctx.request_id;
            }
        }

        var field_buffer: [Self.max_fields]LogField = undefined;
        var mask_buffer: [Self.max_mask_bytes]u8 = undefined;
        const safe_fields = self.redactFields(fields, &field_buffer, &mask_buffer);

        self.sink.write(.{
            .ts_unix_ms = ts,
            .level = level,
            .subsystem = subsystem,
            .message = message,
            .trace_id = trace_id,
            .span_id = span_id,
            .request_id = request_id,
            .kind = kind,
            .fields = safe_fields,
        });
    }

    /// Apply the redaction policy to the fields of a record.
    ///
    /// A field is treated as sensitive when it was created with
    /// `LogField.sensitiveString` or when the mode is `.strict` and the key
    /// looks like a secret. Only string payloads are replaced; other value
    /// types keep their original value.
    ///
    /// Fields beyond `max_fields` are dropped rather than forwarded unredacted.
    fn redactFields(
        self: *Self,
        fields: []const LogField,
        field_buffer: *[Self.max_fields]LogField,
        mask_buffer: *[Self.max_mask_bytes]u8,
    ) []const LogField {
        if (self.redact_mode == .none) return fields;

        const count = @min(fields.len, field_buffer.len);
        var mask_offset: usize = 0;

        for (fields[0..count], 0..) |field, index| {
            const sensitive = field.sensitive or
                (self.redact_mode == .strict and RedactMode.looksSensitiveKey(field.key));

            if (!sensitive) {
                field_buffer[index] = field;
                continue;
            }

            var redacted = field;
            redacted.sensitive = true;

            switch (field.value) {
                .string => |value| {
                    if (self.redact_mode == .partial_prefix) {
                        const needed = @min(RedactMode.default_visible_prefix, value.len) + RedactMode.mask.len;
                        if (mask_offset + needed <= mask_buffer.len) {
                            const masked = RedactMode.partial_prefix.apply(
                                value,
                                mask_buffer[mask_offset..],
                                RedactMode.default_visible_prefix,
                            );
                            mask_offset += masked.len;
                            redacted.value = .{ .string = masked };
                        } else {
                            redacted.value = .{ .string = RedactMode.placeholder };
                        }
                    } else {
                        redacted.value = .{ .string = self.redact_mode.apply(value, mask_buffer[mask_offset..], RedactMode.default_visible_prefix) };
                    }
                },
                else => {},
            }

            field_buffer[index] = redacted;
        }

        return field_buffer[0..count];
    }

    /// Convenience methods.
    pub fn info(self: *Self, message: []const u8, fields: []const LogField) void {
        self.log(.info, "", message, fields);
    }

    pub fn warn(self: *Self, message: []const u8, fields: []const LogField) void {
        self.log(.warn, "", message, fields);
    }

    pub fn err(self: *Self, message: []const u8, fields: []const LogField) void {
        self.log(.err, "", message, fields);
    }

    pub fn debug(self: *Self, message: []const u8, fields: []const LogField) void {
        self.log(.debug, "", message, fields);
    }
};

/// A subsystem-scoped logger that prepends a fixed subsystem prefix.
pub const SubsystemLogger = struct {
    logger: *Logger,
    subsystem: []const u8,
    /// Fields attached to every record emitted through this logger.
    extra_storage: [ChildSelf.max_extra_fields]LogField = undefined,
    extra_count: usize = 0,

    const ChildSelf = @This();

    /// Maximum number of fields that can be attached to a child logger.
    pub const max_extra_fields: usize = 16;
    /// Maximum number of fields carried by an emitted record.
    pub const max_merged_fields: usize = 64;

    pub fn child(self: ChildSelf, sub: []const u8) ChildSelf {
        // Combine subsystem segments with '/'.
        // Use a thread-local buffer to build "parent/child" prefix.
        const combined = combineSubsystem(self.subsystem, sub);
        var next = self;
        next.subsystem = combined;
        return next;
    }

    fn combineSubsystem(parent: []const u8, child_name: []const u8) []const u8 {
        const S = struct {
            threadlocal var storage: [256]u8 = undefined;
        };
        if (parent.len == 0) return child_name;
        const total = parent.len + 1 + child_name.len;
        if (total > S.storage.len) return child_name;
        // If parent already points into our TLS buffer, don't copy from self.
        if (@intFromPtr(parent.ptr) == @intFromPtr(&S.storage)) {
            S.storage[parent.len] = '/';
            @memcpy(S.storage[parent.len + 1 .. total], child_name);
        } else {
            @memcpy(S.storage[0..parent.len], parent);
            S.storage[parent.len] = '/';
            @memcpy(S.storage[parent.len + 1 .. total], child_name);
        }
        return S.storage[0..total];
    }

    /// Attach a field to every record emitted through this logger.
    ///
    /// Fields beyond `max_extra_fields` are dropped.
    pub fn withField(self: ChildSelf, field: LogField) ChildSelf {
        var next = self;
        if (next.extra_count >= ChildSelf.max_extra_fields) return next;
        next.extra_storage[next.extra_count] = field;
        next.extra_count += 1;
        return next;
    }

    /// Attach several fields to every record emitted through this logger.
    ///
    /// Fields beyond `max_extra_fields` are dropped.
    pub fn withFields(self: ChildSelf, fields: []const LogField) ChildSelf {
        var next = self;
        for (fields) |field| {
            if (next.extra_count >= ChildSelf.max_extra_fields) break;
            next.extra_storage[next.extra_count] = field;
            next.extra_count += 1;
        }
        return next;
    }

    pub fn log(self: ChildSelf, level: LogLevel, message: []const u8, fields: []const LogField) void {
        var merged: [ChildSelf.max_merged_fields]LogField = undefined;
        self.logger.log(level, self.subsystem, message, self.mergeFields(fields, &merged));
    }

    /// Log with an explicit record kind (for trace types).
    pub fn logKind(self: ChildSelf, level: LogLevel, kind: LogRecordKind, message: []const u8, fields: []const LogField) void {
        var merged: [ChildSelf.max_merged_fields]LogField = undefined;
        self.logger.logWithKind(level, self.subsystem, message, kind, self.mergeFields(fields, &merged));
    }

    /// Merge the fields attached to this logger with the per-call fields.
    fn mergeFields(self: ChildSelf, fields: []const LogField, buffer: *[ChildSelf.max_merged_fields]LogField) []const LogField {
        if (self.extra_count == 0) return fields;

        const extra = self.extra_storage[0..self.extra_count];
        const count = @min(fields.len + extra.len, buffer.len);

        var index: usize = 0;
        for (extra) |field| {
            if (index >= count) break;
            buffer[index] = field;
            index += 1;
        }
        for (fields) |field| {
            if (index >= count) break;
            buffer[index] = field;
            index += 1;
        }

        return buffer[0..index];
    }

    pub fn info(self: ChildSelf, message: []const u8, fields: []const LogField) void {
        self.log(.info, message, fields);
    }

    pub fn warn(self: ChildSelf, message: []const u8, fields: []const LogField) void {
        self.log(.warn, message, fields);
    }

    pub fn err(self: ChildSelf, message: []const u8, fields: []const LogField) void {
        self.log(.err, message, fields);
    }

    pub fn debug(self: ChildSelf, message: []const u8, fields: []const LogField) void {
        self.log(.debug, message, fields);
    }

    pub fn @"error"(self: ChildSelf, message: []const u8, fields: []const LogField) void {
        self.log(.err, message, fields);
    }
};

test "Logger filters by level" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.init(mem.asLogSink(), .warn);
    defer logger.deinit();

    logger.info("should be filtered", &.{});
    logger.warn("should pass", &.{});
    logger.err("also passes", &.{});

    try std.testing.expectEqual(@as(usize, 2), mem.drain().len);
    try std.testing.expectEqualStrings("should pass", mem.drain()[0].message);
    try std.testing.expectEqualStrings("also passes", mem.drain()[1].message);
}

test "SubsystemLogger scopes subsystem" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.init(mem.asLogSink(), .debug);
    defer logger.deinit();

    const sub = logger.child("myapp");
    sub.info("hello", &.{});

    try std.testing.expectEqual(@as(usize, 1), mem.drain().len);
    try std.testing.expectEqualStrings("myapp", mem.drain()[0].subsystem);
    try std.testing.expectEqualStrings("hello", mem.drain()[0].message);
}

test "SubsystemLogger attaches fields to every record" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.init(mem.asLogSink(), .debug);
    defer logger.deinit();

    const sub = logger.child("myapp").withField(LogField.string("request_id", "r-1"));
    sub.info("hello", &.{LogField.string("step", "one")});
    sub.warn("again", &.{});

    try std.testing.expectEqual(@as(usize, 2), mem.drain().len);

    const first = mem.drain()[0];
    try std.testing.expectEqual(@as(usize, 2), first.fields.len);
    try std.testing.expectEqualStrings("request_id", first.fields[0].key);
    try std.testing.expectEqualStrings("r-1", first.fields[0].value.string);
    try std.testing.expectEqualStrings("step", first.fields[1].key);

    const second = mem.drain()[1];
    try std.testing.expectEqual(@as(usize, 1), second.fields.len);
    try std.testing.expectEqualStrings("request_id", second.fields[0].key);
}

test "SubsystemLogger inherits attached fields in nested children" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.init(mem.asLogSink(), .debug);
    defer logger.deinit();

    logger.child("parent").withField(LogField.string("request_id", "r-2")).child("child").info("hello", &.{});

    const record = mem.drain()[0];
    try std.testing.expectEqualStrings("parent/child", record.subsystem);
    try std.testing.expectEqual(@as(usize, 1), record.fields.len);
    try std.testing.expectEqualStrings("request_id", record.fields[0].key);
}

test "Logger redacts explicitly sensitive fields" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.initWithOptions(mem.asLogSink(), .{
        .min_level = .info,
        .redact_mode = .full,
    });
    defer logger.deinit();

    logger.info("payload", &.{
        LogField.sensitiveString("project_root", "E:/secret/workspace"),
        LogField.string("model", "gpt-5"),
    });

    const record = mem.drain()[0];
    try std.testing.expectEqual(@as(usize, 2), record.fields.len);
    try std.testing.expectEqualStrings("[REDACTED]", record.fields[0].value.string);
    try std.testing.expectEqualStrings("gpt-5", record.fields[1].value.string);
}

test "Logger strict mode redacts secret-looking keys" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.initWithOptions(mem.asLogSink(), .{
        .min_level = .info,
        .redact_mode = .strict,
    });
    defer logger.deinit();

    logger.info("payload", &.{
        LogField.string("api_key", "top-secret"),
        LogField.string("method", "GET"),
    });

    const record = mem.drain()[0];
    try std.testing.expectEqualStrings("[REDACTED]", record.fields[0].value.string);
    try std.testing.expectEqualStrings("GET", record.fields[1].value.string);
}

test "Logger partial prefix mode masks the tail of sensitive values" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.initWithOptions(mem.asLogSink(), .{
        .min_level = .info,
        .redact_mode = .partial_prefix,
    });
    defer logger.deinit();

    logger.info("payload", &.{LogField.sensitiveString("token", "sk-abcdefgh")});

    const record = mem.drain()[0];
    try std.testing.expectEqualStrings("sk-a****", record.fields[0].value.string);
}

test "Logger none mode keeps sensitive values untouched" {
    const MemorySink = @import("sinks/memory.zig").Memory;
    var mem = MemorySink.init(std.testing.allocator, 16);
    defer mem.deinit();

    var logger = Logger.initWithOptions(mem.asLogSink(), .{
        .min_level = .info,
        .redact_mode = .none,
    });
    defer logger.deinit();

    logger.info("payload", &.{LogField.sensitiveString("token", "sk-abcdefgh")});

    const record = mem.drain()[0];
    try std.testing.expectEqualStrings("sk-abcdefgh", record.fields[0].value.string);
}
