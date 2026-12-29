//! Content-addressed change versions with an active pointer and guarded
//! rollback.
//!
//! Borrowed from JiuwenSwarm's RSI harness installer/activation store:
//! accepted changes are immutable, identified by a SHA-256 of their content,
//! and a single active pointer selects the current version. Activating or
//! rolling back verifies the stored content hash first, and rollback is
//! refused while improvement runs are active. The framework only keeps this
//! bookkeeping; applying a change to live behaviour stays in the product
//! layer.
//!
//! The document is persisted atomically (temp file + rename). A pointer write
//! failure restores the previous in-memory active pointer.

const std = @import("std");

const max_file_bytes = 16 * 1024 * 1024;

/// Input for registering a candidate change.
pub const ChangeInput = struct {
    /// What the change targets (tool id, policy name, skill id, ...).
    target: []const u8,
    /// The change payload; together with `target` it defines the content
    /// hash.
    change: []const u8,
    /// Optional provenance: where the change came from.
    source: []const u8 = "",
    /// Optional metric name the change is expected to improve.
    metric: []const u8 = "",
    /// Optional parent version id. Defaults to the active version, if any.
    parent_id: ?[]const u8 = null,
    created_at_unix_ms: i64 = 0,
};

/// One immutable, content-addressed version record.
pub const VersionRecord = struct {
    id: []const u8 = "",
    sha256: []const u8 = "",
    target: []const u8 = "",
    change: []const u8 = "",
    source: []const u8 = "",
    metric: []const u8 = "",
    parent_id: []const u8 = "",
    created_at_unix_ms: i64 = 0,

    pub fn deinit(self: *VersionRecord, allocator: std.mem.Allocator) void {
        freeNonEmpty(allocator, self.id);
        freeNonEmpty(allocator, self.sha256);
        freeNonEmpty(allocator, self.target);
        freeNonEmpty(allocator, self.change);
        freeNonEmpty(allocator, self.source);
        freeNonEmpty(allocator, self.metric);
        freeNonEmpty(allocator, self.parent_id);
    }
};

/// Result of registering a change. `id` is borrowed from the registry and
/// stays valid until the registry is deinitialized.
pub const RegisterOutcome = struct {
    id: []const u8,
    created: bool,
};

/// Guard passed to `rollback`. Mirrors JiuwenSwarm's rule that no queued,
/// running or paused improvement task may exist during a rollback.
pub const RollbackGuard = struct {
    active_runs: usize = 0,
};

pub const LoadError = error{ StorageFailure, InvalidDocument } || std.mem.Allocator.Error;
pub const MutationError = error{ StorageFailure, InvalidChange, VersionCollision } || std.mem.Allocator.Error;
pub const ActivationError = error{ StorageFailure, VersionNotFound, VersionCorrupted, ActiveRunConflict } || std.mem.Allocator.Error;

/// File-backed content-addressed change registry. `path` is borrowed and
/// must outlive the registry.
pub const ChangeRegistry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    active_id: []const u8 = "",
    updated_at_unix_ms: i64 = 0,
    records: std.ArrayListUnmanaged(VersionRecord) = .empty,

    const Self = @This();

    /// Open an existing registry document, or start empty when missing.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8) LoadError!Self {
        var self = Self{ .allocator = allocator, .io = io, .path = path };
        errdefer self.deinit();
        try self.loadExisting();
        return self;
    }

    pub fn deinit(self: *Self) void {
        if (self.active_id.len > 0) self.allocator.free(self.active_id);
        self.active_id = "";
        for (self.records.items) |*record| record.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.records = .empty;
    }

    /// Current active version id, or null when nothing is active.
    pub fn active(self: *const Self) ?[]const u8 {
        return if (self.active_id.len == 0) null else self.active_id;
    }

    /// All retained versions in registration order.
    pub fn versions(self: *const Self) []const VersionRecord {
        return self.records.items;
    }

    /// Look up one version by id.
    pub fn find(self: *const Self, id: []const u8) ?*const VersionRecord {
        for (self.records.items) |*record| {
            if (std.mem.eql(u8, record.id, id)) return record;
        }
        return null;
    }

    /// Register an immutable version. Registering the same target + change
    /// again is idempotent and returns the existing version.
    pub fn register(self: *Self, input: ChangeInput) MutationError!RegisterOutcome {
        if (input.target.len == 0 or input.change.len == 0) return error.InvalidChange;

        const digest = computeDigest(input.target, input.change);
        const hex: [64]u8 = std.fmt.bytesToHex(digest, .lower);
        var id_buffer: [18]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buffer, "v-{s}", .{hex[0..16]}) catch return error.StorageFailure;
        for (self.records.items) |record| {
            if (std.mem.eql(u8, record.sha256, hex[0..])) {
                return .{ .id = record.id, .created = false };
            }
            if (std.mem.eql(u8, record.id, id)) return error.VersionCollision;
        }

        var record = VersionRecord{};
        errdefer record.deinit(self.allocator);
        record.id = try self.allocator.dupe(u8, id);
        record.sha256 = try self.allocator.dupe(u8, hex[0..]);
        record.target = try self.allocator.dupe(u8, input.target);
        record.change = try self.allocator.dupe(u8, input.change);
        record.source = try dupeNonEmpty(self.allocator, input.source);
        record.metric = try dupeNonEmpty(self.allocator, input.metric);
        const parent = input.parent_id orelse self.active_id;
        record.parent_id = try dupeNonEmpty(self.allocator, parent);
        record.created_at_unix_ms = input.created_at_unix_ms;

        try self.records.append(self.allocator, record);
        self.persist() catch |err| {
            var rolled_back = self.records.pop().?;
            rolled_back.deinit(self.allocator);
            return err;
        };
        return .{ .id = self.records.items[self.records.items.len - 1].id, .created = true };
    }

    /// Make a retained version active. Verifies the stored content hash
    /// before switching; re-activating the active version is a no-op.
    pub fn activate(self: *Self, id: []const u8, ts_unix_ms: i64) ActivationError!void {
        const index = self.indexOf(id) orelse return error.VersionNotFound;
        try self.switchActive(index, ts_unix_ms);
    }

    /// Roll back to any retained version. Refused while improvement runs are
    /// active; rolling back to the already-active version is a no-op that
    /// returns before the guard and hash checks.
    pub fn rollback(self: *Self, id: []const u8, guard: RollbackGuard, ts_unix_ms: i64) ActivationError!void {
        const index = self.indexOf(id) orelse return error.VersionNotFound;
        if (std.mem.eql(u8, self.active_id, id)) return;
        if (guard.active_runs > 0) return error.ActiveRunConflict;
        try self.switchActive(index, ts_unix_ms);
    }

    fn switchActive(self: *Self, index: usize, ts_unix_ms: i64) ActivationError!void {
        const target = &self.records.items[index];
        if (!recordIntegrity(target)) return error.VersionCorrupted;
        if (std.mem.eql(u8, self.active_id, target.id)) return;

        const new_active = try self.allocator.dupe(u8, target.id);
        const old_active = self.active_id;
        const old_updated = self.updated_at_unix_ms;
        self.active_id = new_active;
        self.updated_at_unix_ms = ts_unix_ms;
        self.persist() catch |err| {
            self.allocator.free(new_active);
            self.active_id = old_active;
            self.updated_at_unix_ms = old_updated;
            return err;
        };
        if (old_active.len > 0) self.allocator.free(old_active);
    }

    fn indexOf(self: *const Self, id: []const u8) ?usize {
        for (self.records.items, 0..) |record, index| {
            if (std.mem.eql(u8, record.id, id)) return index;
        }
        return null;
    }

    fn loadExisting(self: *Self) LoadError!void {
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, std.Io.Limit.limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageFailure,
        };
        defer self.allocator.free(data);

        const parsed = std.json.parseFromSlice(WireDocument, self.allocator, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidDocument,
        };
        defer parsed.deinit();

        if (parsed.value.schema_version != 1) return error.InvalidDocument;

        for (parsed.value.versions) |wire| {
            if (wire.id.len == 0 or wire.sha256.len != 64) return error.InvalidDocument;
            var record = VersionRecord{};
            errdefer record.deinit(self.allocator);
            record.id = try self.allocator.dupe(u8, wire.id);
            record.sha256 = try self.allocator.dupe(u8, wire.sha256);
            record.target = try self.allocator.dupe(u8, wire.target);
            record.change = try self.allocator.dupe(u8, wire.change);
            record.source = try dupeNonEmpty(self.allocator, wire.source);
            record.metric = try dupeNonEmpty(self.allocator, wire.metric);
            record.parent_id = try dupeNonEmpty(self.allocator, wire.parent_id);
            record.created_at_unix_ms = wire.created_at_unix_ms;

            if (self.indexOf(record.id) != null) return error.InvalidDocument;
            try self.records.append(self.allocator, record);
        }

        if (parsed.value.active_id.len > 0) {
            if (self.indexOf(parsed.value.active_id) == null) return error.InvalidDocument;
            self.active_id = try self.allocator.dupe(u8, parsed.value.active_id);
        }
        self.updated_at_unix_ms = parsed.value.updated_at_unix_ms;
    }

    fn persist(self: *Self) (error{StorageFailure} || std.mem.Allocator.Error)!void {
        const wire_versions = try self.allocator.alloc(WireRecord, self.records.items.len);
        defer self.allocator.free(wire_versions);
        for (self.records.items, 0..) |record, index| {
            wire_versions[index] = .{
                .id = record.id,
                .sha256 = record.sha256,
                .target = record.target,
                .change = record.change,
                .source = record.source,
                .metric = record.metric,
                .parent_id = record.parent_id,
                .created_at_unix_ms = record.created_at_unix_ms,
            };
        }
        const document = WireDocument{
            .schema_version = 1,
            .active_id = self.active_id,
            .updated_at_unix_ms = self.updated_at_unix_ms,
            .versions = wire_versions,
        };
        const json = std.json.Stringify.valueAlloc(self.allocator, document, .{}) catch return error.OutOfMemory;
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
};

const WireRecord = struct {
    id: []const u8,
    sha256: []const u8,
    target: []const u8,
    change: []const u8,
    source: []const u8 = "",
    metric: []const u8 = "",
    parent_id: []const u8 = "",
    created_at_unix_ms: i64 = 0,
};

const WireDocument = struct {
    schema_version: u32 = 1,
    active_id: []const u8 = "",
    updated_at_unix_ms: i64 = 0,
    versions: []const WireRecord = &.{},
};

fn computeDigest(target: []const u8, change: []const u8) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(target);
    hasher.update(&[_]u8{0});
    hasher.update(change);
    return hasher.finalResult();
}

fn recordIntegrity(record: *const VersionRecord) bool {
    const digest = computeDigest(record.target, record.change);
    const hex: [64]u8 = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, record.sha256, hex[0..])) return false;
    var id_buffer: [18]u8 = undefined;
    const expected_id = std.fmt.bufPrint(&id_buffer, "v-{s}", .{hex[0..16]}) catch return false;
    return std.mem.eql(u8, record.id, expected_id);
}

fn dupeNonEmpty(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len == 0) return "";
    return allocator.dupe(u8, text);
}

fn freeNonEmpty(allocator: std.mem.Allocator, text: []const u8) void {
    if (text.len > 0) allocator.free(text);
}

// ── Tests ────────────────────────────────────────────────────────────────────

fn tempPath(tmp: *std.testing.TmpDir, filename: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], filename });
}

test "change registry content-addresses and deduplicates versions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "registry.json");
    defer std.testing.allocator.free(path);

    var registry = try ChangeRegistry.init(std.testing.allocator, std.testing.io, path);
    defer registry.deinit();

    const first = try registry.register(.{
        .target = "tool.search",
        .change = "use fewer results",
        .source = "insight-1",
    });
    try std.testing.expect(first.created);
    try std.testing.expectEqual(@as(usize, 18), first.id.len);
    try std.testing.expect(std.mem.startsWith(u8, first.id, "v-"));

    const duplicate = try registry.register(.{
        .target = "tool.search",
        .change = "use fewer results",
        .source = "different-source",
    });
    try std.testing.expect(!duplicate.created);
    try std.testing.expectEqualStrings(first.id, duplicate.id);
    try std.testing.expectEqual(@as(usize, 1), registry.versions().len);

    const other = try registry.register(.{
        .target = "tool.search",
        .change = "use more results",
    });
    try std.testing.expect(other.created);
    try std.testing.expect(!std.mem.eql(u8, first.id, other.id));
    try std.testing.expectEqual(@as(usize, 2), registry.versions().len);

    try std.testing.expectError(error.InvalidChange, registry.register(.{ .target = "", .change = "x" }));
    try std.testing.expectError(error.InvalidChange, registry.register(.{ .target = "x", .change = "" }));
}

test "change registry persists versions and activation across instances" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "registry-active.json");
    defer std.testing.allocator.free(path);

    var first_id: []u8 = undefined;
    defer std.testing.allocator.free(first_id);
    var second_id: []u8 = undefined;
    defer std.testing.allocator.free(second_id);

    {
        var registry = try ChangeRegistry.init(std.testing.allocator, std.testing.io, path);
        defer registry.deinit();
        try std.testing.expect(registry.active() == null);

        const first = try registry.register(.{
            .target = "prompt.compaction",
            .change = "keep recent messages",
            .created_at_unix_ms = 100,
        });
        first_id = try std.testing.allocator.dupe(u8, first.id);
        try registry.activate(first.id, 110);
        try std.testing.expectEqualStrings(first.id, registry.active().?);

        const second = try registry.register(.{
            .target = "prompt.compaction",
            .change = "summarize older turns",
            .created_at_unix_ms = 200,
        });
        second_id = try std.testing.allocator.dupe(u8, second.id);
        try std.testing.expectEqualStrings(first_id, registry.find(second.id).?.parent_id);
        try registry.activate(second.id, 210);
        // Re-activating the active id is a no-op.
        try registry.activate(second.id, 220);
    }

    {
        var registry = try ChangeRegistry.init(std.testing.allocator, std.testing.io, path);
        defer registry.deinit();
        try std.testing.expectEqualStrings(second_id, registry.active().?);
        try std.testing.expectEqual(@as(usize, 2), registry.versions().len);
        try std.testing.expectEqualStrings("keep recent messages", registry.find(first_id).?.change);
        // Re-activating the active id is a no-op and keeps the last pointer
        // change timestamp.
        try std.testing.expectEqual(@as(i64, 210), registry.updated_at_unix_ms);
    }
}

test "change registry rollback enforces the active-run guard and persists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "registry-rollback.json");
    defer std.testing.allocator.free(path);

    var first_id: []u8 = undefined;
    defer std.testing.allocator.free(first_id);
    var second_id: []u8 = undefined;
    defer std.testing.allocator.free(second_id);

    {
        var registry = try ChangeRegistry.init(std.testing.allocator, std.testing.io, path);
        defer registry.deinit();
        const first = try registry.register(.{ .target = "tool.a", .change = "v1" });
        first_id = try std.testing.allocator.dupe(u8, first.id);
        try registry.activate(first.id, 1);
        const second = try registry.register(.{ .target = "tool.a", .change = "v2" });
        second_id = try std.testing.allocator.dupe(u8, second.id);
        try registry.activate(second.id, 2);

        try std.testing.expectError(error.ActiveRunConflict, registry.rollback(first_id, .{ .active_runs = 1 }, 3));
        try std.testing.expectEqualStrings(second_id, registry.active().?);

        // Rolling back to the already-active version is a no-op even while a
        // run is active.
        try registry.rollback(second_id, .{ .active_runs = 1 }, 3);

        try registry.rollback(first_id, .{ .active_runs = 0 }, 4);
        try std.testing.expectEqualStrings(first_id, registry.active().?);
        try std.testing.expectError(error.VersionNotFound, registry.rollback("v-missing", .{}, 5));
        try std.testing.expectError(error.VersionNotFound, registry.activate("v-missing", 5));
    }

    {
        var registry = try ChangeRegistry.init(std.testing.allocator, std.testing.io, path);
        defer registry.deinit();
        try std.testing.expectEqualStrings(first_id, registry.active().?);
        try std.testing.expectEqual(@as(i64, 4), registry.updated_at_unix_ms);
    }
}

test "change registry detects corrupted content before activation or rollback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "registry-corrupt.json");
    defer std.testing.allocator.free(path);

    var corrupted_id: []u8 = undefined;
    defer std.testing.allocator.free(corrupted_id);

    {
        var registry = try ChangeRegistry.init(std.testing.allocator, std.testing.io, path);
        defer registry.deinit();
        const first = try registry.register(.{ .target = "tool.a", .change = "good" });
        try registry.activate(first.id, 1);
        const second = try registry.register(.{ .target = "tool.b", .change = "payload" });
        corrupted_id = try std.testing.allocator.dupe(u8, second.id);
    }

    // Tamper with the stored payload while keeping the original hash.
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, std.Io.Limit.limited(max_file_bytes));
    defer std.testing.allocator.free(data);
    const mutable = try std.testing.allocator.dupe(u8, data);
    defer std.testing.allocator.free(mutable);
    const hit = std.mem.indexOf(u8, mutable, "payload") orelse return error.TestExpectedEqual;
    @memcpy(mutable[hit .. hit + "payload".len], "changes");
    var file = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, mutable);

    var registry = try ChangeRegistry.init(std.testing.allocator, std.testing.io, path);
    defer registry.deinit();
    try std.testing.expectError(error.VersionCorrupted, registry.activate(corrupted_id, 2));
    try std.testing.expectError(error.VersionCorrupted, registry.rollback(corrupted_id, .{}, 2));
}

test "change registry rejects invalid documents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "registry-bad.json");
    defer std.testing.allocator.free(path);

    const dir = std.Io.Dir.cwd();
    const parent = std.fs.path.dirname(path).?;
    try dir.createDirPath(std.testing.io, parent);
    var file = try dir.createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "{\"schema_version\":99}");

    try std.testing.expectError(error.InvalidDocument, ChangeRegistry.init(std.testing.allocator, std.testing.io, path));
}
