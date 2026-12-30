const std = @import("std");
const store_mod = @import("store.zig");

pub const EpisodicMemory = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(store_mod.MemoryEntry),
    capacity: usize,
    const Self = @This();
    const vtable = store_mod.MemoryStore.VTable{
        .store = storeErased,
        .recall = recallErased,
        .forget = forgetErased,
        .count = countErased,
        .clear = clearErased,
    };
    pub fn init(allocator: std.mem.Allocator, capacity: usize) Self {
        return .{ .allocator = allocator, .entries = .empty, .capacity = capacity };
    }
    pub fn deinit(self: *Self) void {
        for (self.entries.items) |*e| e.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }
    pub fn asMemoryStore(self: *Self) store_mod.MemoryStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
    pub fn store(self: *Self, entry: store_mod.MemoryEntry) store_mod.MemoryStore.StoreError!void {
        for (self.entries.items) |existing| {
            if (std.mem.eql(u8, existing.id, entry.id)) return error.EntryAlreadyExists;
        }
        if (self.entries.items.len >= self.capacity) {
            var oldest = self.entries.orderedRemove(0);
            oldest.deinit(self.allocator);
        }
        var cloned = try entry.clone(self.allocator);
        self.entries.append(self.allocator, cloned) catch {
            cloned.deinit(self.allocator);
            return error.OutOfMemory;
        };
    }
    pub fn recall(self: *Self, allocator: std.mem.Allocator, query: store_mod.MemoryQuery) ![]store_mod.MemoryEntry {
        var results = std.ArrayListUnmanaged(store_mod.MemoryEntry).empty;
        errdefer {
            for (results.items) |*r| r.deinit(allocator);
            results.deinit(allocator);
        }
        var idx: usize = self.entries.items.len;
        while (idx > 0) {
            idx -= 1;
            const cur = self.entries.items[idx];
            if (query.since_ms) |since| if (cur.ts_unix_ms < since) continue;
            if (query.key) |k| if (!std.mem.eql(u8, cur.key, k)) continue;
            if (query.search) |s| {
                if (std.mem.indexOf(u8, cur.key, s) == null and std.mem.indexOf(u8, cur.value, s) == null) continue;
            }
            if (query.tag) |t| {
                var matched = false;
                for (cur.tags) |tag| if (std.mem.eql(u8, tag, t)) {
                    matched = true;
                    break;
                };
                if (!matched) continue;
            }
            if (results.items.len >= query.limit) break;
            try results.append(allocator, try cur.clone(allocator));
        }
        return results.toOwnedSlice(allocator);
    }
    pub fn forget(self: *Self, id: []const u8) store_mod.MemoryStore.StoreError!void {
        for (self.entries.items, 0..) |*e, idx| {
            if (std.mem.eql(u8, e.id, id)) {
                var removed = self.entries.orderedRemove(idx);
                removed.deinit(self.allocator);
                return;
            }
        }
        return error.EntryNotFound;
    }
    pub fn count(self: *const Self) usize {
        return self.entries.items.len;
    }
    pub fn clear(self: *Self) void {
        for (self.entries.items) |*e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
    }
    fn storeErased(ptr: *anyopaque, entry: store_mod.MemoryEntry) store_mod.MemoryStore.StoreError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.store(entry);
    }
    fn recallErased(ptr: *anyopaque, allocator: std.mem.Allocator, query: store_mod.MemoryQuery) store_mod.MemoryStore.StoreError![]store_mod.MemoryEntry {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.recall(allocator, query);
    }
    fn forgetErased(ptr: *anyopaque, id: []const u8) store_mod.MemoryStore.StoreError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.forget(id);
    }
    fn countErased(ptr: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.count();
    }
    fn clearErased(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.clear();
    }
};

test "basic crud" {
    var mem = EpisodicMemory.init(std.testing.allocator, 8);
    defer mem.deinit();
    const e1 = store_mod.MemoryEntry{ .id = "m1", .key = "k", .value = "v" };
    try mem.store(e1);
    try std.testing.expectEqual(@as(usize, 1), mem.count());
    try mem.forget("m1");
    try std.testing.expectEqual(@as(usize, 0), mem.count());
}

fn freeRecall(allocator: std.mem.Allocator, entries: []store_mod.MemoryEntry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

test "episodic memory evicts oldest entry at capacity" {
    var mem = EpisodicMemory.init(std.testing.allocator, 2);
    defer mem.deinit();
    var store = mem.asMemoryStore();

    try store.store(.{ .id = "m1", .key = "k", .value = "one", .ts_unix_ms = 1 });
    try store.store(.{ .id = "m2", .key = "k", .value = "two", .ts_unix_ms = 2 });
    try store.store(.{ .id = "m3", .key = "k", .value = "three", .ts_unix_ms = 3 });
    try std.testing.expectEqual(@as(usize, 2), store.count());
    try std.testing.expectError(error.EntryNotFound, store.forget("m1"));

    const hits = try store.recall(std.testing.allocator, .{});
    defer freeRecall(std.testing.allocator, hits);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("m3", hits[0].id);
    try std.testing.expectEqualStrings("m2", hits[1].id);
}

test "episodic memory filters and orders recall results" {
    var mem = EpisodicMemory.init(std.testing.allocator, 8);
    defer mem.deinit();
    const entries = [_]store_mod.MemoryEntry{
        .{ .id = "m1", .key = "decision.retry", .value = "{\"strategy\":\"backoff\"}", .tags = &.{"retry"}, .ts_unix_ms = 1000 },
        .{ .id = "m2", .key = "note", .value = "retry budget is three", .tags = &.{ "retry", "budget" }, .ts_unix_ms = 2000 },
        .{ .id = "m3", .key = "decision.retry", .value = "{\"strategy\":\"fail\"}", .tags = &.{"http"}, .ts_unix_ms = 3000 },
    };
    for (entries) |entry| try mem.store(entry);

    const limited = try mem.recall(std.testing.allocator, .{ .key = "decision.retry", .limit = 1 });
    defer freeRecall(std.testing.allocator, limited);
    try std.testing.expectEqual(@as(usize, 1), limited.len);
    try std.testing.expectEqualStrings("m3", limited[0].id);

    const searched = try mem.recall(std.testing.allocator, .{ .search = "budget" });
    defer freeRecall(std.testing.allocator, searched);
    try std.testing.expectEqual(@as(usize, 1), searched.len);
    try std.testing.expectEqualStrings("m2", searched[0].id);

    const tagged = try mem.recall(std.testing.allocator, .{ .tag = "retry", .since_ms = 1500 });
    defer freeRecall(std.testing.allocator, tagged);
    try std.testing.expectEqual(@as(usize, 1), tagged.len);
    try std.testing.expectEqualStrings("m2", tagged[0].id);
}

test "episodic memory rejects duplicates and clears entries" {
    var mem = EpisodicMemory.init(std.testing.allocator, 4);
    defer mem.deinit();
    try mem.store(.{ .id = "m1", .key = "k", .value = "v" });
    try std.testing.expectError(error.EntryAlreadyExists, mem.store(.{ .id = "m1", .key = "k", .value = "other" }));
    try std.testing.expectError(error.EntryNotFound, mem.forget("missing"));
    mem.clear();
    try std.testing.expectEqual(@as(usize, 0), mem.count());
    try mem.store(.{ .id = "m1", .key = "k", .value = "v2" });
    try std.testing.expectEqual(@as(usize, 1), mem.count());
}
