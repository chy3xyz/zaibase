//! In-memory sink for testing and runtime buffering.

const std = @import("std");
const LogRecord = @import("../record.zig").LogRecord;
const LogField = @import("../field.zig").LogField;
const LogSink = @import("../sink.zig").LogSink;

/// Owned copies of the borrowed payloads a retained record points to.
const Owned = struct {
    message: ?[]u8 = null,
    subsystem: ?[]u8 = null,
    fields: ?[]LogField = null,
    strings: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *Owned, allocator: std.mem.Allocator) void {
        for (self.strings.items) |item| allocator.free(item);
        self.strings.deinit(allocator);
        if (self.fields) |fields| allocator.free(fields);
        if (self.message) |message| allocator.free(message);
        if (self.subsystem) |subsystem| allocator.free(subsystem);
    }
};

/// Ring-buffer sink that stores the last N records in memory.
///
/// Retained records own their payload: the sink copies message, subsystem and
/// field values so a record stays valid after the logging call returns.
pub const Memory = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayListUnmanaged(LogRecord),
    owned: std.ArrayListUnmanaged(Owned),
    capacity: usize,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, capacity: usize) Self {
        return .{
            .allocator = allocator,
            .records = .empty,
            .owned = .empty,
            .capacity = capacity,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.owned.items) |*item| item.deinit(self.allocator);
        self.owned.deinit(self.allocator);
        self.records.deinit(self.allocator);
    }

    pub fn asLogSink(self: *Self) LogSink {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &.{
                .write = writeErased,
                .flush = flushErased,
                .deinit = deinitErased,
            },
        };
    }

    pub fn drain(self: *Self) []LogRecord {
        return self.records.items;
    }

    pub fn latest(self: *const Self) ?LogRecord {
        if (self.records.items.len == 0) return null;
        return self.records.items[self.records.items.len - 1];
    }

    pub fn snapshot(self: *const Self) []const LogRecord {
        return self.records.items;
    }

    pub fn count(self: *const Self) usize {
        return self.records.items.len;
    }

    pub fn recordAt(self: *const Self, index: usize) ?LogRecord {
        if (index >= self.records.items.len) return null;
        return self.records.items[index];
    }

    fn writeErased(ptr: *anyopaque, record: LogRecord) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.writeRecord(record) catch {};
    }

    fn writeRecord(self: *Self, record: LogRecord) !void {
        var owned = Owned{};
        errdefer owned.deinit(self.allocator);

        const message = try self.allocator.dupe(u8, record.message);
        owned.message = message;

        const subsystem = try self.allocator.dupe(u8, record.subsystem);
        owned.subsystem = subsystem;

        const fields = try self.allocator.alloc(LogField, record.fields.len);
        owned.fields = fields;

        for (record.fields, 0..) |field, index| {
            var copy = field;

            const key = try self.allocator.dupe(u8, field.key);
            try owned.strings.append(self.allocator, key);
            copy.key = key;

            switch (field.value) {
                .string => |value| {
                    const text = try self.allocator.dupe(u8, value);
                    try owned.strings.append(self.allocator, text);
                    copy.value = .{ .string = text };
                },
                else => {},
            }

            fields[index] = copy;
        }

        var view = record;
        view.message = message;
        view.subsystem = subsystem;
        view.fields = fields;

        if (self.records.items.len >= self.capacity) {
            self.releaseOldest();
        }

        try self.records.append(self.allocator, view);
        errdefer _ = self.records.pop();

        try self.owned.append(self.allocator, owned);
    }

    fn releaseOldest(self: *Self) void {
        if (self.owned.items.len == 0) return;
        var owned = self.owned.orderedRemove(0);
        owned.deinit(self.allocator);
        _ = self.records.orderedRemove(0);
    }

    fn flushErased(_: *anyopaque) void {}

    fn deinitErased(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

test "Memory sink stores and drains" {
    var sink = Memory.init(std.testing.allocator, 4);
    defer sink.deinit();

    const ls = sink.asLogSink();
    ls.write(.{ .ts_unix_ms = 1, .level = .info, .subsystem = "test", .message = "hello" });
    ls.write(.{ .ts_unix_ms = 2, .level = .err, .subsystem = "test", .message = "fail" });

    try std.testing.expectEqual(@as(usize, 2), sink.drain().len);
    try std.testing.expectEqualStrings("hello", sink.drain()[0].message);
}

test "Memory sink drops oldest when full" {
    var sink = Memory.init(std.testing.allocator, 2);
    defer sink.deinit();

    const ls = sink.asLogSink();
    ls.write(.{ .ts_unix_ms = 1, .level = .info, .subsystem = "t", .message = "a" });
    ls.write(.{ .ts_unix_ms = 2, .level = .info, .subsystem = "t", .message = "b" });
    ls.write(.{ .ts_unix_ms = 3, .level = .info, .subsystem = "t", .message = "c" });

    try std.testing.expectEqual(@as(usize, 2), sink.drain().len);
    try std.testing.expectEqualStrings("b", sink.drain()[0].message);
    try std.testing.expectEqualStrings("c", sink.drain()[1].message);
}

test "Memory sink retains owned field payloads" {
    var sink = Memory.init(std.testing.allocator, 4);
    defer sink.deinit();

    var fields = [_]LogField{LogField.string("key", "value")};
    const ls = sink.asLogSink();
    ls.write(.{
        .ts_unix_ms = 1,
        .level = .info,
        .subsystem = "t",
        .message = "m",
        .fields = fields[0..],
    });

    // Overwrite the caller buffer: the retained record must stay intact.
    fields[0].value = .{ .string = "mutated" };
    fields[0].key = "mutated";

    try std.testing.expectEqualStrings("value", sink.drain()[0].fields[0].value.string);
    try std.testing.expectEqualStrings("key", sink.drain()[0].fields[0].key);
}
