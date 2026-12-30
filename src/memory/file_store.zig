//! JSONL file-backed memory store.
//!
//! Every entry is stored as one JSON object per line. The store keeps entries
//! in memory for fast recall and rewrites the file atomically (temp file +
//! rename) after each mutation, so another process can open the same path and
//! recover everything that was stored.

const std = @import("std");
const store_mod = @import("store.zig");

pub const MemoryEntry = store_mod.MemoryEntry;
pub const MemoryQuery = store_mod.MemoryQuery;
pub const MemoryStore = store_mod.MemoryStore;

/// Errors returned when opening a file-backed memory store.
pub const LoadError = MemoryStore.StoreError || error{InvalidEntry};

const max_file_bytes = 16 * 1024 * 1024;

/// JSONL-backed memory store implementing the `MemoryStore` vtable.
///
/// The `path` passed to `init` is borrowed and must outlive the store.
/// `capacity` defaults to 0 (unlimited); a non-zero capacity evicts the oldest
/// entry when full, matching `EpisodicMemory`'s ring-buffer behaviour.
pub const FileMemoryStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    entries: std.ArrayListUnmanaged(MemoryEntry) = .empty,
    capacity: usize = 0,

    const Self = @This();

    const vtable = MemoryStore.VTable{
        .store = storeErased,
        .recall = recallErased,
        .forget = forgetErased,
        .count = countErased,
        .clear = clearErased,
    };

    /// Open (or create lazily) a JSONL memory file with unlimited capacity.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8) LoadError!Self {
        return initOptions(allocator, io, path, 0);
    }

    /// Open a JSONL memory file with a maximum number of entries (0 = unlimited).
    pub fn initOptions(allocator: std.mem.Allocator, io: std.Io, path: []const u8, capacity: usize) LoadError!Self {
        var self = Self{
            .allocator = allocator,
            .io = io,
            .path = path,
            .capacity = capacity,
        };
        errdefer self.deinit();
        try self.loadExisting();
        return self;
    }

    pub fn deinit(self: *Self) void {
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.entries = .empty;
    }

    pub fn asMemoryStore(self: *Self) MemoryStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn store(self: *Self, entry: MemoryEntry) MemoryStore.StoreError!void {
        for (self.entries.items) |existing| {
            if (std.mem.eql(u8, existing.id, entry.id)) return error.EntryAlreadyExists;
        }

        const cloned = try entry.clone(self.allocator);
        self.entries.append(self.allocator, cloned) catch |err| {
            var discarded = cloned;
            discarded.deinit(self.allocator);
            return err;
        };

        var evicted: ?MemoryEntry = null;
        if (self.capacity > 0 and self.entries.items.len > self.capacity) {
            evicted = self.entries.orderedRemove(0);
        }

        self.persist() catch |err| {
            var rolled_back = self.entries.pop().?;
            rolled_back.deinit(self.allocator);
            if (evicted) |old| {
                self.entries.insert(self.allocator, 0, old) catch {
                    var discarded = old;
                    discarded.deinit(self.allocator);
                };
            }
            return err;
        };

        if (evicted) |*old| old.deinit(self.allocator);
    }

    pub fn recall(self: *Self, allocator: std.mem.Allocator, query: MemoryQuery) MemoryStore.StoreError![]MemoryEntry {
        var results = std.ArrayListUnmanaged(MemoryEntry).empty;
        errdefer {
            for (results.items) |*entry| entry.deinit(allocator);
            results.deinit(allocator);
        }

        var index: usize = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const current = self.entries.items[index];
            if (query.since_ms) |since| if (current.ts_unix_ms < since) continue;
            if (query.key) |key| if (!std.mem.eql(u8, current.key, key)) continue;
            if (query.search) |search| {
                if (std.mem.indexOf(u8, current.key, search) == null and
                    std.mem.indexOf(u8, current.value, search) == null) continue;
            }
            if (query.tag) |tag| {
                var matched = false;
                for (current.tags) |candidate| {
                    if (std.mem.eql(u8, candidate, tag)) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) continue;
            }
            if (results.items.len >= query.limit) break;
            const copy = try current.clone(allocator);
            results.append(allocator, copy) catch |err| {
                var discarded = copy;
                discarded.deinit(allocator);
                return err;
            };
        }
        return results.toOwnedSlice(allocator);
    }

    pub fn forget(self: *Self, id: []const u8) MemoryStore.StoreError!void {
        for (self.entries.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.id, id)) continue;
            const removed = self.entries.orderedRemove(index);
            self.persist() catch |err| {
                self.entries.insert(self.allocator, index, removed) catch {
                    var discarded = removed;
                    discarded.deinit(self.allocator);
                };
                return err;
            };
            var freed = removed;
            freed.deinit(self.allocator);
            return;
        }
        return error.EntryNotFound;
    }

    pub fn count(self: *const Self) usize {
        return self.entries.items.len;
    }

    /// Remove all entries. The vtable signature cannot report an error, so a
    /// storage failure while rewriting the (empty) file is swallowed after the
    /// in-memory entries were cleared.
    pub fn clear(self: *Self) void {
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.persist() catch {};
    }

    pub fn storeErased(ptr: *anyopaque, entry: MemoryEntry) MemoryStore.StoreError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.store(entry);
    }

    pub fn recallErased(ptr: *anyopaque, allocator: std.mem.Allocator, query: MemoryQuery) MemoryStore.StoreError![]MemoryEntry {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.recall(allocator, query);
    }

    pub fn forgetErased(ptr: *anyopaque, id: []const u8) MemoryStore.StoreError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.forget(id);
    }

    pub fn countErased(ptr: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.count();
    }

    pub fn clearErased(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.clear();
    }

    fn loadExisting(self: *Self) LoadError!void {
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, std.Io.Limit.limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageFailure,
        };
        defer self.allocator.free(data);

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            const entry = try parseLine(self.allocator, line);
            self.entries.append(self.allocator, entry) catch |err| {
                var discarded = entry;
                discarded.deinit(self.allocator);
                return err;
            };
        }

        if (self.capacity > 0 and self.entries.items.len > self.capacity) {
            const excess = self.entries.items.len - self.capacity;
            for (self.entries.items[0..excess]) |*entry| entry.deinit(self.allocator);
            std.mem.copyForwards(MemoryEntry, self.entries.items[0..self.capacity], self.entries.items[excess..]);
            self.entries.shrinkRetainingCapacity(self.capacity);
        }
    }

    fn persist(self: *Self) MemoryStore.StoreError!void {
        const json = try self.serializeAll();
        defer self.allocator.free(json);

        const dir = std.Io.Dir.cwd();
        if (std.fs.path.dirname(self.path)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
                dir.createDirPath(self.io, parent) catch return error.StorageFailure;
            }
        }

        const temp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.path});
        defer self.allocator.free(temp_path);

        var temp_present = true;
        var file = dir.createFile(self.io, temp_path, .{ .truncate = true }) catch return error.StorageFailure;
        defer file.close(self.io);
        defer if (temp_present) dir.deleteFile(self.io, temp_path) catch {};
        file.writeStreamingAll(self.io, json) catch return error.StorageFailure;
        dir.rename(temp_path, dir, self.path, self.io) catch return error.StorageFailure;
        temp_present = false;
    }

    fn serializeAll(self: *const Self) error{OutOfMemory}![]u8 {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buffer.deinit(self.allocator);
        for (self.entries.items) |entry| {
            try appendEntryJson(self.allocator, &buffer, entry);
        }
        return buffer.toOwnedSlice(self.allocator);
    }
};

fn appendEntryJson(allocator: std.mem.Allocator, buffer: *std.ArrayListUnmanaged(u8), entry: MemoryEntry) error{OutOfMemory}!void {
    try buffer.appendSlice(allocator, "{\"id\":");
    try buffer.print(allocator, "{f}", .{std.json.fmt(entry.id, .{})});
    try buffer.appendSlice(allocator, ",\"key\":");
    try buffer.print(allocator, "{f}", .{std.json.fmt(entry.key, .{})});
    try buffer.appendSlice(allocator, ",\"value\":");
    try buffer.print(allocator, "{f}", .{std.json.fmt(entry.value, .{})});
    try buffer.appendSlice(allocator, ",\"tags\":[");
    for (entry.tags, 0..) |tag, index| {
        if (index > 0) try buffer.append(allocator, ',');
        try buffer.print(allocator, "{f}", .{std.json.fmt(tag, .{})});
    }
    try buffer.appendSlice(allocator, "],\"ts_unix_ms\":");
    try buffer.print(allocator, "{d}", .{entry.ts_unix_ms});
    try buffer.appendSlice(allocator, ",\"ttl_ms\":");
    try buffer.print(allocator, "{d}", .{entry.ttl_ms});
    try buffer.appendSlice(allocator, "}\n");
}

fn parseLine(allocator: std.mem.Allocator, line: []const u8) LoadError!MemoryEntry {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEntry,
    };
    const object = switch (root) {
        .object => |value| value,
        else => return error.InvalidEntry,
    };

    const id = switch (object.get("id") orelse return error.InvalidEntry) {
        .string => |text| text,
        else => return error.InvalidEntry,
    };
    const key = switch (object.get("key") orelse return error.InvalidEntry) {
        .string => |text| text,
        else => return error.InvalidEntry,
    };
    const value = switch (object.get("value") orelse return error.InvalidEntry) {
        .string => |text| text,
        else => return error.InvalidEntry,
    };

    var tags: []const []const u8 = &.{};
    if (object.get("tags")) |tags_value| {
        const array = switch (tags_value) {
            .array => |items| items,
            else => return error.InvalidEntry,
        };
        const list = try arena.alloc([]const u8, array.items.len);
        for (array.items, 0..) |item, index| {
            list[index] = switch (item) {
                .string => |text| text,
                else => return error.InvalidEntry,
            };
        }
        tags = list;
    }

    const ts_unix_ms = jsonInt(object, "ts_unix_ms") orelse return error.InvalidEntry;
    const ttl_ms = jsonInt(object, "ttl_ms") orelse return error.InvalidEntry;
    if (ttl_ms < 0) return error.InvalidEntry;

    const borrowed = MemoryEntry{
        .id = id,
        .key = key,
        .value = value,
        .tags = tags,
        .ts_unix_ms = ts_unix_ms,
        .ttl_ms = @intCast(ttl_ms),
    };
    return try borrowed.clone(allocator);
}

fn jsonInt(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |number| number,
        else => null,
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────

fn tempPath(tmp: *std.testing.TmpDir, filename: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], filename });
}

test "file memory store persists entries across instances" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "memory.jsonl");
    defer std.testing.allocator.free(path);

    {
        var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, path);
        defer store.deinit();
        const entries = [_]MemoryEntry{
            .{ .id = "m1", .key = "decision.retry", .value = "{\"strategy\":\"backoff\"}", .tags = &.{ "retry", "http" }, .ts_unix_ms = 1000 },
            .{ .id = "m2", .key = "note", .value = "line\nwith \"quotes\" and \\ slash", .ts_unix_ms = 2000, .ttl_ms = 500 },
        };
        for (entries) |entry| try store.store(entry);
        try std.testing.expectError(error.EntryAlreadyExists, store.store(entries[0]));
        try std.testing.expectEqual(@as(usize, 2), store.count());
    }

    {
        var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, path);
        defer store.deinit();
        try std.testing.expectEqual(@as(usize, 2), store.count());

        const by_key = try store.recall(std.testing.allocator, .{ .key = "decision.retry" });
        defer {
            for (by_key) |*entry| entry.deinit(std.testing.allocator);
            std.testing.allocator.free(by_key);
        }
        try std.testing.expectEqual(@as(usize, 1), by_key.len);
        try std.testing.expectEqualStrings("{\"strategy\":\"backoff\"}", by_key[0].value);
        try std.testing.expectEqual(@as(usize, 2), by_key[0].tags.len);
        try std.testing.expectEqualStrings("http", by_key[0].tags[1]);

        const by_tag = try store.recall(std.testing.allocator, .{ .tag = "retry" });
        defer {
            for (by_tag) |*entry| entry.deinit(std.testing.allocator);
            std.testing.allocator.free(by_tag);
        }
        try std.testing.expectEqual(@as(usize, 1), by_tag.len);

        const all = try store.recall(std.testing.allocator, .{ .since_ms = 2000 });
        defer {
            for (all) |*entry| entry.deinit(std.testing.allocator);
            std.testing.allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 1), all.len);
        try std.testing.expectEqualStrings("line\nwith \"quotes\" and \\ slash", all[0].value);
        try std.testing.expectEqual(@as(u64, 500), all[0].ttl_ms);

        try store.forget("m1");
        try std.testing.expectError(error.EntryNotFound, store.forget("missing"));
    }

    {
        var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, path);
        defer store.deinit();
        try std.testing.expectEqual(@as(usize, 1), store.count());
        store.clear();
        try std.testing.expectEqual(@as(usize, 0), store.count());
    }

    {
        var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, path);
        defer store.deinit();
        try std.testing.expectEqual(@as(usize, 0), store.count());
    }
}

test "file memory store evicts oldest entries at capacity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "bounded.jsonl");
    defer std.testing.allocator.free(path);

    {
        var store = try FileMemoryStore.initOptions(std.testing.allocator, std.testing.io, path, 2);
        defer store.deinit();
        try store.store(.{ .id = "m1", .key = "k", .value = "one", .ts_unix_ms = 1 });
        try store.store(.{ .id = "m2", .key = "k", .value = "two", .ts_unix_ms = 2 });
        try store.store(.{ .id = "m3", .key = "k", .value = "three", .ts_unix_ms = 3 });
        try std.testing.expectEqual(@as(usize, 2), store.count());
    }

    {
        var store = try FileMemoryStore.initOptions(std.testing.allocator, std.testing.io, path, 2);
        defer store.deinit();
        try std.testing.expectEqual(@as(usize, 2), store.count());
        const hits = try store.asMemoryStore().recall(std.testing.allocator, .{});
        defer {
            for (hits) |*entry| entry.deinit(std.testing.allocator);
            std.testing.allocator.free(hits);
        }
        try std.testing.expectEqual(@as(usize, 2), hits.len);
        try std.testing.expectEqualStrings("m3", hits[0].id);
        try std.testing.expectEqualStrings("m2", hits[1].id);
    }
}

test "file memory store rejects malformed lines" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "corrupt.jsonl");
    defer std.testing.allocator.free(path);

    var file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{ .truncate = true });
    try file.writeStreamingAll(std.testing.io, "{not json}\n");
    file.close(std.testing.io);

    try std.testing.expectError(error.InvalidEntry, FileMemoryStore.init(std.testing.allocator, std.testing.io, path));

    // Empty file is valid and opens as an empty store.
    const empty_path = try tempPath(&tmp, "empty.jsonl");
    defer std.testing.allocator.free(empty_path);
    var empty_file = try std.Io.Dir.cwd().createFile(std.testing.io, empty_path, .{ .truncate = true });
    empty_file.close(std.testing.io);
    var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, empty_path);
    defer store.deinit();
    try std.testing.expectEqual(@as(usize, 0), store.count());
}

test "file memory store creates parent directories and persists clear" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/nested/memory.jsonl",
        .{tmp.sub_path[0..]},
    );
    defer std.testing.allocator.free(path);

    {
        var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, path);
        defer store.deinit();
        try store.store(.{ .id = "m1", .key = "decision.retry", .value = "retry budget", .tags = &.{"retry"}, .ts_unix_ms = 1000 });
    }
    {
        var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, path);
        defer store.deinit();
        const hits = try store.recall(std.testing.allocator, .{ .search = "budget", .limit = 4 });
        defer {
            for (hits) |*entry| entry.deinit(std.testing.allocator);
            std.testing.allocator.free(hits);
        }
        try std.testing.expectEqual(@as(usize, 1), hits.len);
        try std.testing.expectEqualStrings("decision.retry", hits[0].key);
        store.clear();
    }
    {
        var store = try FileMemoryStore.init(std.testing.allocator, std.testing.io, path);
        defer store.deinit();
        try std.testing.expectEqual(@as(usize, 0), store.count());
    }
}

test "file memory store rejects malformed entry fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bad_lines = [_][]const u8{
        "{\"id\":\"m1\",\"key\":\"k\",\"tags\":[],\"ts_unix_ms\":1,\"ttl_ms\":0}\n",
        "{\"id\":\"m1\",\"key\":\"k\",\"value\":\"v\",\"tags\":\"bad\",\"ts_unix_ms\":1,\"ttl_ms\":0}\n",
        "{\"id\":\"m1\",\"key\":\"k\",\"value\":\"v\",\"tags\":[],\"ts_unix_ms\":1,\"ttl_ms\":-5}\n",
    };
    for (bad_lines, 0..) |line, index| {
        const name = try std.fmt.allocPrint(std.testing.allocator, "bad_{d}.jsonl", .{index});
        defer std.testing.allocator.free(name);
        const path = try tempPath(&tmp, name);
        defer std.testing.allocator.free(path);
        var file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{ .truncate = true });
        try file.writeStreamingAll(std.testing.io, line);
        file.close(std.testing.io);
        try std.testing.expectError(error.InvalidEntry, FileMemoryStore.init(std.testing.allocator, std.testing.io, path));
    }
}
