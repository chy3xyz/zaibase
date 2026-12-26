//! Vector storage for retrieval-augmented generation.
//!
//! `VectorStore` is a vtable interface so products can back it with any
//! database; `InMemoryVectorStore` is a dependency-free implementation that
//! scores records with cosine similarity.

const std = @import("std");

/// Errors a vector store may report.
pub const VectorStoreError = error{
    /// A record or query vector does not match the store dimension.
    DimensionMismatch,
} || std.mem.Allocator.Error;

/// Errors reported when restoring a store from a JSON snapshot.
pub const VectorStoreSnapshotError = error{
    /// The snapshot document is malformed or inconsistent.
    InvalidSnapshot,
} || VectorStoreError;

/// A record to index. The store copies everything it keeps.
pub const VectorRecord = struct {
    id: []const u8,
    vector: []const f32,
    text: ?[]const u8 = null,
};

/// One search result. Owns its strings; release with `deinit` / `freeHits`.
pub const VectorHit = struct {
    id: []u8,
    score: f32,
    text: ?[]u8 = null,

    pub fn deinit(self: *VectorHit, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        if (self.text) |text| allocator.free(text);
    }
};

/// Release a slice of hits returned by `VectorStore.search`.
pub fn freeHits(allocator: std.mem.Allocator, hits: []VectorHit) void {
    for (hits) |*hit| hit.deinit(allocator);
    allocator.free(hits);
}

/// Vector store vtable interface.
pub const VectorStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Insert or replace a record by id.
        upsert: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, record: VectorRecord) VectorStoreError!void,
        /// Return the `top_k` most similar records, best first.
        search: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, query: []const f32, top_k: usize) VectorStoreError![]VectorHit,
        count: *const fn (ptr: *anyopaque) usize,
        deinit: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
    };

    pub fn upsert(self: VectorStore, allocator: std.mem.Allocator, record: VectorRecord) VectorStoreError!void {
        return self.vtable.upsert(self.ptr, allocator, record);
    }

    pub fn search(self: VectorStore, allocator: std.mem.Allocator, query: []const f32, top_k: usize) VectorStoreError![]VectorHit {
        return self.vtable.search(self.ptr, allocator, query, top_k);
    }

    pub fn count(self: VectorStore) usize {
        return self.vtable.count(self.ptr);
    }

    pub fn deinit(self: VectorStore, allocator: std.mem.Allocator) void {
        self.vtable.deinit(self.ptr, allocator);
    }
};

const StoredRecord = struct {
    id: []u8,
    vector: []f32,
    text: ?[]u8 = null,
};

const ScoredRecord = struct {
    index: usize,
    score: f32,
};

/// Dependency-free in-memory vector store using cosine similarity.
pub const InMemoryVectorStore = struct {
    allocator: std.mem.Allocator,
    dimension: ?usize = null,
    records: std.ArrayListUnmanaged(StoredRecord) = .empty,

    const Self = @This();

    const vtable = VectorStore.VTable{
        .upsert = upsertErased,
        .search = searchErased,
        .count = countErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    pub fn store(self: *Self) VectorStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    /// Free every stored record. The store must not be used afterwards.
    pub fn deinit(self: *Self) void {
        for (self.records.items) |record| {
            self.allocator.free(record.id);
            self.allocator.free(record.vector);
            if (record.text) |text| self.allocator.free(text);
        }
        self.records.deinit(self.allocator);
        self.records = .empty;
        self.dimension = null;
    }

    /// Insert or replace a record. The store owns a deep copy.
    pub fn upsert(self: *Self, allocator: std.mem.Allocator, record: VectorRecord) VectorStoreError!void {
        _ = allocator;
        if (record.vector.len == 0) return error.DimensionMismatch;
        if (self.dimension) |dim| {
            if (dim != record.vector.len) return error.DimensionMismatch;
        } else {
            self.dimension = record.vector.len;
        }

        for (self.records.items) |*existing| {
            if (!std.mem.eql(u8, existing.id, record.id)) continue;
            const new_vector = try self.allocator.dupe(f32, record.vector);
            errdefer self.allocator.free(new_vector);
            const new_text: ?[]u8 = if (record.text) |text| try self.allocator.dupe(u8, text) else null;
            errdefer if (new_text) |text| self.allocator.free(text);
            self.allocator.free(existing.vector);
            if (existing.text) |text| self.allocator.free(text);
            existing.vector = new_vector;
            existing.text = new_text;
            return;
        }

        const id_copy = try self.allocator.dupe(u8, record.id);
        errdefer self.allocator.free(id_copy);
        const vector_copy = try self.allocator.dupe(f32, record.vector);
        errdefer self.allocator.free(vector_copy);
        const text_copy: ?[]u8 = if (record.text) |text| try self.allocator.dupe(u8, text) else null;
        errdefer if (text_copy) |text| self.allocator.free(text);
        try self.records.append(self.allocator, .{
            .id = id_copy,
            .vector = vector_copy,
            .text = text_copy,
        });
    }

    /// Return up to `top_k` hits best-first. Hits are allocated with `allocator`.
    pub fn search(self: *Self, allocator: std.mem.Allocator, query: []const f32, top_k: usize) VectorStoreError![]VectorHit {
        if (top_k == 0 or self.records.items.len == 0) return allocator.alloc(VectorHit, 0);
        const dimension = self.dimension orelse return allocator.alloc(VectorHit, 0);
        if (query.len != dimension) return error.DimensionMismatch;

        var scored: std.ArrayListUnmanaged(ScoredRecord) = .empty;
        defer scored.deinit(allocator);
        for (self.records.items, 0..) |record, index| {
            try scored.append(allocator, .{
                .index = index,
                .score = cosineSimilarity(query, record.vector),
            });
        }
        std.mem.sort(ScoredRecord, scored.items, {}, struct {
            fn lessThan(_: void, a: ScoredRecord, b: ScoredRecord) bool {
                return a.score > b.score;
            }
        }.lessThan);

        const limit = @min(top_k, scored.items.len);
        const hits = try allocator.alloc(VectorHit, limit);
        var built: usize = 0;
        errdefer {
            for (hits[0..built]) |*hit| hit.deinit(allocator);
            allocator.free(hits);
        }

        for (scored.items[0..limit]) |entry| {
            const record = self.records.items[entry.index];
            const id_copy = try allocator.dupe(u8, record.id);
            errdefer allocator.free(id_copy);
            const text_copy: ?[]u8 = if (record.text) |text| try allocator.dupe(u8, text) else null;
            errdefer if (text_copy) |text| allocator.free(text);
            hits[built] = .{ .id = id_copy, .score = entry.score, .text = text_copy };
            built += 1;
        }
        return hits;
    }

    pub fn count(self: *const Self) usize {
        return self.records.items.len;
    }

    /// Serialize the store as JSON: `{"dimension":N,"records":[...]}`.
    ///
    /// The output can be restored with `fromJson` into an empty store or one
    /// holding different data; restoring replaces the previous contents.
    pub fn toJson(self: *const Self, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const SnapshotRecord = struct {
            id: []const u8,
            vector: []const f32,
            text: ?[]const u8,
        };
        const Snapshot = struct {
            dimension: ?usize,
            records: []const SnapshotRecord,
        };

        const records = try allocator.alloc(SnapshotRecord, self.records.items.len);
        defer allocator.free(records);
        for (self.records.items, 0..) |record, index| {
            records[index] = .{ .id = record.id, .vector = record.vector, .text = record.text };
        }
        const snapshot: Snapshot = .{ .dimension = self.dimension, .records = records };
        return std.json.Stringify.valueAlloc(allocator, snapshot, .{});
    }

    /// Restore the store from a snapshot written by `toJson`.
    ///
    /// The snapshot is fully validated and copied before the store is
    /// modified, so an invalid document leaves the existing contents intact.
    pub fn fromJson(self: *Self, allocator: std.mem.Allocator, json: []const u8) VectorStoreSnapshotError!void {
        _ = allocator;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSnapshot,
        };
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |object| object,
            else => return error.InvalidSnapshot,
        };
        const dimension: ?usize = if (root.get("dimension")) |value| switch (value) {
            .null => null,
            .integer => |n| if (n > 0) @as(usize, @intCast(n)) else return error.InvalidSnapshot,
            else => return error.InvalidSnapshot,
        } else return error.InvalidSnapshot;
        const records_array = switch (root.get("records") orelse return error.InvalidSnapshot) {
            .array => |array| array,
            else => return error.InvalidSnapshot,
        };
        if (records_array.items.len > 0 and dimension == null) return error.InvalidSnapshot;

        var records: std.ArrayListUnmanaged(StoredRecord) = .empty;
        errdefer {
            for (records.items) |record| {
                self.allocator.free(record.id);
                self.allocator.free(record.vector);
                if (record.text) |text| self.allocator.free(text);
            }
            records.deinit(self.allocator);
        }

        for (records_array.items) |item| {
            const object = switch (item) {
                .object => |object| object,
                else => return error.InvalidSnapshot,
            };
            const id = switch (object.get("id") orelse return error.InvalidSnapshot) {
                .string => |text| text,
                else => return error.InvalidSnapshot,
            };
            for (records.items) |existing| {
                if (std.mem.eql(u8, existing.id, id)) return error.InvalidSnapshot;
            }
            const vector_array = switch (object.get("vector") orelse return error.InvalidSnapshot) {
                .array => |array| array,
                else => return error.InvalidSnapshot,
            };
            if (vector_array.items.len == 0) return error.InvalidSnapshot;
            if (dimension) |dim| {
                if (vector_array.items.len != dim) return error.InvalidSnapshot;
            }

            const vector = try self.allocator.alloc(f32, vector_array.items.len);
            errdefer self.allocator.free(vector);
            for (vector_array.items, 0..) |entry, index| {
                vector[index] = switch (entry) {
                    .float => |value| @floatCast(value),
                    .integer => |value| @floatFromInt(value),
                    else => return error.InvalidSnapshot,
                };
            }
            const text: ?[]u8 = if (object.get("text")) |text_value| switch (text_value) {
                .null => null,
                .string => |value| try self.allocator.dupe(u8, value),
                else => return error.InvalidSnapshot,
            } else null;
            errdefer if (text) |value| self.allocator.free(value);
            const id_copy = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(id_copy);
            try records.append(self.allocator, .{ .id = id_copy, .vector = vector, .text = text });
        }

        // Commit only after the whole snapshot validated and copied.
        for (self.records.items) |record| {
            self.allocator.free(record.id);
            self.allocator.free(record.vector);
            if (record.text) |text| self.allocator.free(text);
        }
        self.records.deinit(self.allocator);
        self.records = records;
        self.dimension = dimension;
    }

    pub fn upsertErased(ptr: *anyopaque, allocator: std.mem.Allocator, record: VectorRecord) VectorStoreError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.upsert(allocator, record);
    }

    pub fn searchErased(ptr: *anyopaque, allocator: std.mem.Allocator, query: []const f32, top_k: usize) VectorStoreError![]VectorHit {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.search(allocator, query, top_k);
    }

    pub fn countErased(ptr: *anyopaque) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.count();
    }

    pub fn deinitErased(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        _ = allocator;
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

fn cosineSimilarity(a: []const f32, b: []const f32) f32 {
    var dot_product: f32 = 0;
    var norm_a: f32 = 0;
    var norm_b: f32 = 0;
    for (a, b) |x, y| {
        dot_product += x * y;
        norm_a += x * x;
        norm_b += y * y;
    }
    if (norm_a == 0 or norm_b == 0) return 0;
    return dot_product / (@sqrt(norm_a) * @sqrt(norm_b));
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "in-memory vector store upserts searches and replaces records" {
    var raw = InMemoryVectorStore.init(std.testing.allocator);
    defer raw.deinit();
    const store = raw.store();

    try store.upsert(std.testing.allocator, .{ .id = "a", .vector = &.{ 1, 0 }, .text = "first" });
    try store.upsert(std.testing.allocator, .{ .id = "b", .vector = &.{ 0, 1 }, .text = "second" });
    try std.testing.expectEqual(@as(usize, 2), store.count());

    const hits = try store.search(std.testing.allocator, &.{ 0.9, 0.1 }, 2);
    defer freeHits(std.testing.allocator, hits);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("a", hits[0].id);
    try std.testing.expectEqualStrings("first", hits[0].text.?);
    try std.testing.expect(hits[0].score > hits[1].score);

    // Upserting the same id replaces the record instead of duplicating it.
    try store.upsert(std.testing.allocator, .{ .id = "a", .vector = &.{ 0, 1 }, .text = "moved" });
    try std.testing.expectEqual(@as(usize, 2), store.count());
    const replaced = try store.search(std.testing.allocator, &.{ 0, 1 }, 1);
    defer freeHits(std.testing.allocator, replaced);
    try std.testing.expectEqualStrings("a", replaced[0].id);
    try std.testing.expectEqualStrings("moved", replaced[0].text.?);

    // Dimension mismatch is rejected.
    try std.testing.expectError(error.DimensionMismatch, store.upsert(std.testing.allocator, .{ .id = "c", .vector = &.{1} }));
    try std.testing.expectError(error.DimensionMismatch, store.search(std.testing.allocator, &.{1}, 1));

    // top_k larger than the store is clamped.
    const all = try store.search(std.testing.allocator, &.{ 1, 1 }, 10);
    defer freeHits(std.testing.allocator, all);
    try std.testing.expectEqual(@as(usize, 2), all.len);

    // top_k == 0 yields an empty slice.
    const none = try store.search(std.testing.allocator, &.{ 1, 1 }, 0);
    defer freeHits(std.testing.allocator, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "in-memory vector store snapshots to json and restores" {
    var source = InMemoryVectorStore.init(std.testing.allocator);
    defer source.deinit();
    const src_store = source.store();
    try src_store.upsert(std.testing.allocator, .{ .id = "a", .vector = &.{ 1, 0, 0 }, .text = "alpha" });
    try src_store.upsert(std.testing.allocator, .{ .id = "b", .vector = &.{ 0.25, 0.5, 0.25 }, .text = null });

    const json = try source.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);

    var restored = InMemoryVectorStore.init(std.testing.allocator);
    defer restored.deinit();
    // Restoring into a store that already holds differently shaped data
    // replaces its contents.
    try restored.upsert(std.testing.allocator, .{ .id = "old", .vector = &.{ 1, 0 } });
    try restored.fromJson(std.testing.allocator, json);

    try std.testing.expectEqual(@as(usize, 2), restored.count());
    const hits = try restored.store().search(std.testing.allocator, &.{ 1, 0, 0 }, 2);
    defer freeHits(std.testing.allocator, hits);
    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("a", hits[0].id);
    try std.testing.expectEqualStrings("alpha", hits[0].text.?);
    try std.testing.expect(@abs(hits[0].score - 1.0) < 1e-6);
    try std.testing.expectEqualStrings("b", hits[1].id);
    try std.testing.expect(hits[1].text == null);

    // Invalid snapshots are rejected without touching existing contents.
    try std.testing.expectError(error.InvalidSnapshot, restored.fromJson(std.testing.allocator, "not json"));
    try std.testing.expectError(
        error.InvalidSnapshot,
        restored.fromJson(std.testing.allocator, "{\"dimension\":3,\"records\":[{\"id\":\"x\",\"vector\":[1,2]}]}"),
    );
    try std.testing.expectError(
        error.InvalidSnapshot,
        restored.fromJson(std.testing.allocator, "{\"dimension\":2,\"records\":[{\"id\":\"x\",\"vector\":[1,2]},{\"id\":\"x\",\"vector\":[1,2]}]}"),
    );
    try std.testing.expectError(
        error.InvalidSnapshot,
        restored.fromJson(std.testing.allocator, "{\"dimension\":null,\"records\":[{\"id\":\"x\",\"vector\":[1]}]}"),
    );
    try std.testing.expectEqual(@as(usize, 2), restored.count());
    const still_there = try restored.store().search(std.testing.allocator, &.{ 1, 0, 0 }, 1);
    defer freeHits(std.testing.allocator, still_there);
    try std.testing.expectEqualStrings("a", still_there[0].id);

    // An empty store round-trips to an empty store.
    var empty = InMemoryVectorStore.init(std.testing.allocator);
    defer empty.deinit();
    try empty.fromJson(std.testing.allocator, "{\"dimension\":null,\"records\":[]}");
    try std.testing.expectEqual(@as(usize, 0), empty.count());
    const empty_json = try empty.toJson(std.testing.allocator);
    defer std.testing.allocator.free(empty_json);
    var empty_restored = InMemoryVectorStore.init(std.testing.allocator);
    defer empty_restored.deinit();
    try empty_restored.fromJson(std.testing.allocator, empty_json);
    try std.testing.expectEqual(@as(usize, 0), empty_restored.count());
}
