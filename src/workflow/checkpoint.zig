//! Workflow checkpoint persistence.
//!
//! A checkpoint records how far a workflow run progressed so a later run (in
//! the same process or after a restart) can resume without re-executing steps
//! that already completed. The substrate ships two stores:
//! - `MemoryCheckpointStore`: in-process, for tests and single-process retries;
//! - `FileCheckpointStore`: JSON files on disk, surviving process restarts.
//!
//! Checkpoints are advisory state: the store never executes steps. The
//! `WorkflowRunner` persists progress after every step and clears the
//! checkpoint once a run finishes.

const std = @import("std");

/// Errors reported by a checkpoint store.
pub const CheckpointError = error{
    /// The stored payload is not a valid checkpoint document.
    InvalidCheckpoint,
    /// The backing storage could not be read or written.
    StorageFailure,
} || std.mem.Allocator.Error;

/// Persisted progress of one workflow run.
pub const WorkflowCheckpoint = struct {
    /// Workflow identifier the checkpoint belongs to.
    workflow_id: []const u8,
    /// Index of the next step to execute.
    next_step_index: usize,
    /// Steps that completed successfully so far.
    completed_steps: usize,
    /// Number of steps in the definition when the checkpoint was written.
    total_steps: usize,
    /// Fingerprint of the workflow definition the checkpoint was written
    /// against (see `WorkflowDefinition.fingerprint`). A zero value marks a
    /// legacy checkpoint that did not record one; runners treat it as stale
    /// and never resume from it.
    definition_hash: u64 = 0,
    /// Output of the last successful step, if any.
    last_output_json: ?[]const u8 = null,
    /// Wall-clock time when the checkpoint was written (unix milliseconds).
    updated_at_unix_ms: i64 = 0,

    /// Release the owned strings. The checkpoint must not be reused afterwards.
    pub fn deinit(self: *WorkflowCheckpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.workflow_id);
        if (self.last_output_json) |value| allocator.free(value);
    }

    /// Deep-copy the checkpoint with `allocator`.
    pub fn clone(self: *const WorkflowCheckpoint, allocator: std.mem.Allocator) CheckpointError!WorkflowCheckpoint {
        const workflow_id = try allocator.dupe(u8, self.workflow_id);
        errdefer allocator.free(workflow_id);
        const last_output_json: ?[]u8 = if (self.last_output_json) |value|
            try allocator.dupe(u8, value)
        else
            null;
        return .{
            .workflow_id = workflow_id,
            .next_step_index = self.next_step_index,
            .completed_steps = self.completed_steps,
            .total_steps = self.total_steps,
            .definition_hash = self.definition_hash,
            .last_output_json = last_output_json,
            .updated_at_unix_ms = self.updated_at_unix_ms,
        };
    }

    /// Serialize the checkpoint as a JSON object.
    pub fn toJson(self: *const WorkflowCheckpoint, allocator: std.mem.Allocator) CheckpointError![]u8 {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buffer.deinit(allocator);

        try buffer.appendSlice(allocator, "{\"workflow_id\":");
        try buffer.print(allocator, "{f}", .{std.json.fmt(self.workflow_id, .{})});
        try buffer.print(allocator, ",\"definition_hash\":\"{x:0>16}\",\"next_step_index\":{d},\"completed_steps\":{d},\"total_steps\":{d},\"updated_at_unix_ms\":{d},\"last_output_json\":", .{
            self.definition_hash,
            self.next_step_index,
            self.completed_steps,
            self.total_steps,
            self.updated_at_unix_ms,
        });
        if (self.last_output_json) |value| {
            try buffer.print(allocator, "{f}", .{std.json.fmt(value, .{})});
        } else {
            try buffer.appendSlice(allocator, "null");
        }
        try buffer.append(allocator, '}');
        return buffer.toOwnedSlice(allocator);
    }

    /// Parse a checkpoint produced by `toJson`. Allocates with `allocator`.
    pub fn fromJson(allocator: std.mem.Allocator, json: []const u8) CheckpointError!WorkflowCheckpoint {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidCheckpoint,
        };
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |object| object,
            else => return error.InvalidCheckpoint,
        };
        const workflow_id = switch (root.get("workflow_id") orelse return error.InvalidCheckpoint) {
            .string => |text| text,
            else => return error.InvalidCheckpoint,
        };

        // Validate every scalar before allocating, so an invalid document
        // never leaks the strings duplicated below.
        const next_step_index = try jsonUsize(root, "next_step_index");
        const completed_steps = try jsonUsize(root, "completed_steps");
        const total_steps = try jsonUsize(root, "total_steps");
        const updated_at_unix_ms = try jsonI64(root, "updated_at_unix_ms");
        const definition_hash = try jsonHash(root);

        var last_output_json: ?[]const u8 = null;
        if (root.get("last_output_json")) |value| {
            switch (value) {
                .null => {},
                .string => |text| last_output_json = try allocator.dupe(u8, text),
                else => return error.InvalidCheckpoint,
            }
        }
        errdefer if (last_output_json) |text| allocator.free(text);

        const workflow_id_copy = try allocator.dupe(u8, workflow_id);
        return .{
            .workflow_id = workflow_id_copy,
            .next_step_index = next_step_index,
            .completed_steps = completed_steps,
            .total_steps = total_steps,
            .definition_hash = definition_hash,
            .last_output_json = last_output_json,
            .updated_at_unix_ms = updated_at_unix_ms,
        };
    }
};

/// The definition fingerprint is stored as a 16-digit hex string so values
/// above the signed 64-bit JSON integer range round-trip verbatim. A missing
/// field yields 0 (legacy checkpoint).
fn jsonHash(object: std.json.ObjectMap) CheckpointError!u64 {
    const value = object.get("definition_hash") orelse return 0;
    return switch (value) {
        .string => |text| std.fmt.parseInt(u64, text, 16) catch error.InvalidCheckpoint,
        else => error.InvalidCheckpoint,
    };
}

fn jsonUsize(object: std.json.ObjectMap, key: []const u8) CheckpointError!usize {
    const value = object.get(key) orelse return error.InvalidCheckpoint;
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else error.InvalidCheckpoint,
        else => error.InvalidCheckpoint,
    };
}

fn jsonI64(object: std.json.ObjectMap, key: []const u8) CheckpointError!i64 {
    const value = object.get(key) orelse return error.InvalidCheckpoint;
    return switch (value) {
        .integer => |n| n,
        else => error.InvalidCheckpoint,
    };
}

/// Checkpoint store vtable interface.
pub const WorkflowCheckpointStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Persist a copy of `checkpoint`. The store owns the copy; the caller
        /// keeps ownership of the passed value.
        save: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, checkpoint: WorkflowCheckpoint) CheckpointError!void,
        /// Load a checkpoint by workflow id (allocated with `allocator`), or
        /// null when no checkpoint exists.
        load: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!?WorkflowCheckpoint,
        /// Remove a checkpoint; clearing a missing checkpoint is not an error.
        clear: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!void,
        name: *const fn (ptr: *anyopaque) []const u8,
        deinit: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void,
    };

    pub fn save(self: WorkflowCheckpointStore, allocator: std.mem.Allocator, checkpoint: WorkflowCheckpoint) CheckpointError!void {
        return self.vtable.save(self.ptr, allocator, checkpoint);
    }

    pub fn load(self: WorkflowCheckpointStore, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!?WorkflowCheckpoint {
        return self.vtable.load(self.ptr, allocator, workflow_id);
    }

    pub fn clear(self: WorkflowCheckpointStore, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!void {
        return self.vtable.clear(self.ptr, allocator, workflow_id);
    }

    pub fn name(self: WorkflowCheckpointStore) []const u8 {
        return self.vtable.name(self.ptr);
    }

    pub fn deinit(self: WorkflowCheckpointStore, allocator: std.mem.Allocator) void {
        self.vtable.deinit(self.ptr, allocator);
    }
};

/// In-memory checkpoint store keyed by workflow id.
pub const MemoryCheckpointStore = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(WorkflowCheckpoint) = .empty,

    const Self = @This();

    const vtable = WorkflowCheckpointStore.VTable{
        .save = saveErased,
        .load = loadErased,
        .clear = clearErased,
        .name = nameErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    pub fn store(self: *Self) WorkflowCheckpointStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn deinit(self: *Self) void {
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.entries = .empty;
    }

    pub fn save(self: *Self, allocator: std.mem.Allocator, checkpoint: WorkflowCheckpoint) CheckpointError!void {
        _ = allocator;
        const copy = try checkpoint.clone(self.allocator);
        errdefer {
            var owned = copy;
            owned.deinit(self.allocator);
        }
        for (self.entries.items) |*existing| {
            if (!std.mem.eql(u8, existing.workflow_id, copy.workflow_id)) continue;
            existing.deinit(self.allocator);
            existing.* = copy;
            return;
        }
        try self.entries.append(self.allocator, copy);
    }

    pub fn load(self: *Self, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!?WorkflowCheckpoint {
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.workflow_id, workflow_id)) continue;
            return try entry.clone(allocator);
        }
        return null;
    }

    pub fn clear(self: *Self, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!void {
        _ = allocator;
        for (self.entries.items, 0..) |*entry, index| {
            if (!std.mem.eql(u8, entry.workflow_id, workflow_id)) continue;
            var removed = self.entries.orderedRemove(index);
            removed.deinit(self.allocator);
            return;
        }
    }

    pub fn saveErased(ptr: *anyopaque, allocator: std.mem.Allocator, checkpoint: WorkflowCheckpoint) CheckpointError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.save(allocator, checkpoint);
    }

    pub fn loadErased(ptr: *anyopaque, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!?WorkflowCheckpoint {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.load(allocator, workflow_id);
    }

    pub fn clearErased(ptr: *anyopaque, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.clear(allocator, workflow_id);
    }

    pub fn nameErased(_: *anyopaque) []const u8 {
        return "memory";
    }

    pub fn deinitErased(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        _ = allocator;
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

/// JSON-file checkpoint store. Each workflow gets one file named after a
/// hash of its id under `dir_path`, so arbitrary workflow ids never leak into
/// filesystem paths.
pub const FileCheckpointStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,

    const Self = @This();

    const vtable = WorkflowCheckpointStore.VTable{
        .save = saveErased,
        .load = loadErased,
        .clear = clearErased,
        .name = nameErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) Self {
        return .{ .allocator = allocator, .io = io, .dir_path = dir_path };
    }

    pub fn store(self: *Self) WorkflowCheckpointStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn deinit(self: *Self) void {
        _ = self;
    }

    fn checkpointPath(self: *const Self, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError![]u8 {
        const offset: u64 = 1469598103934665603;
        const prime: u64 = 1099511628211;
        var hash: u64 = offset;
        for (workflow_id) |byte| {
            hash ^= byte;
            hash *%= prime;
        }
        return std.fmt.allocPrint(allocator, "{s}/workflow-{x:0>16}.json", .{ self.dir_path, hash });
    }

    pub fn save(self: *Self, allocator: std.mem.Allocator, checkpoint: WorkflowCheckpoint) CheckpointError!void {
        const path = try self.checkpointPath(allocator, checkpoint.workflow_id);
        defer allocator.free(path);
        const json = try checkpoint.toJson(allocator);
        defer allocator.free(json);

        const dir = std.Io.Dir.cwd();
        dir.createDirPath(self.io, self.dir_path) catch return error.StorageFailure;

        // Write to a temporary file and rename it over the target so a crash
        // mid-write cannot leave a half-written checkpoint behind.
        const temp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
        defer allocator.free(temp_path);
        var temp_present = true;
        {
            var file = dir.createFile(self.io, temp_path, .{ .truncate = true }) catch return error.StorageFailure;
            defer file.close(self.io);
            defer if (temp_present) dir.deleteFile(self.io, temp_path) catch {};
            file.writeStreamingAll(self.io, json) catch return error.StorageFailure;
            dir.rename(temp_path, dir, path, self.io) catch return error.StorageFailure;
            temp_present = false;
        }
    }

    pub fn load(self: *Self, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!?WorkflowCheckpoint {
        const path = try self.checkpointPath(allocator, workflow_id);
        defer allocator.free(path);
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return error.StorageFailure,
        };
        defer allocator.free(data);

        var loaded = try WorkflowCheckpoint.fromJson(allocator, data);
        errdefer loaded.deinit(allocator);
        if (!std.mem.eql(u8, loaded.workflow_id, workflow_id)) return error.InvalidCheckpoint;
        return loaded;
    }

    pub fn clear(self: *Self, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!void {
        const path = try self.checkpointPath(allocator, workflow_id);
        defer allocator.free(path);
        std.Io.Dir.cwd().deleteFile(self.io, path) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return error.StorageFailure,
        };
    }

    pub fn saveErased(ptr: *anyopaque, allocator: std.mem.Allocator, checkpoint: WorkflowCheckpoint) CheckpointError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.save(allocator, checkpoint);
    }

    pub fn loadErased(ptr: *anyopaque, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!?WorkflowCheckpoint {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.load(allocator, workflow_id);
    }

    pub fn clearErased(ptr: *anyopaque, allocator: std.mem.Allocator, workflow_id: []const u8) CheckpointError!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.clear(allocator, workflow_id);
    }

    pub fn nameErased(_: *anyopaque) []const u8 {
        return "json-file";
    }

    pub fn deinitErased(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        _ = allocator;
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

test "workflow checkpoint survives a JSON round trip" {
    const source = WorkflowCheckpoint{
        .workflow_id = "workflow.roundtrip",
        .next_step_index = 2,
        .completed_steps = 2,
        .total_steps = 5,
        .definition_hash = 0xcbf29ce484222325,
        .last_output_json = "{\"quote\":\"hi\",\"line\":\"a\\nb\"}",
        .updated_at_unix_ms = 1_700_000_000_000,
    };
    const json = try source.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);

    var parsed = try WorkflowCheckpoint.fromJson(std.testing.allocator, json);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("workflow.roundtrip", parsed.workflow_id);
    try std.testing.expectEqual(@as(usize, 2), parsed.next_step_index);
    try std.testing.expectEqual(@as(usize, 2), parsed.completed_steps);
    try std.testing.expectEqual(@as(usize, 5), parsed.total_steps);
    try std.testing.expectEqual(@as(u64, 0xcbf29ce484222325), parsed.definition_hash);
    try std.testing.expectEqualStrings(source.last_output_json.?, parsed.last_output_json.?);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), parsed.updated_at_unix_ms);

    // A legacy checkpoint without the fingerprint field parses with hash 0.
    var legacy = try WorkflowCheckpoint.fromJson(std.testing.allocator, "{\"workflow_id\":\"x\",\"next_step_index\":1,\"completed_steps\":1,\"total_steps\":2,\"updated_at_unix_ms\":0}");
    defer legacy.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), legacy.definition_hash);
    // A malformed fingerprint value is rejected without leaking.
    try std.testing.expectError(error.InvalidCheckpoint, WorkflowCheckpoint.fromJson(std.testing.allocator, "{\"workflow_id\":\"x\",\"next_step_index\":0,\"completed_steps\":0,\"total_steps\":1,\"updated_at_unix_ms\":0,\"definition_hash\":123}"));

    try std.testing.expectError(error.InvalidCheckpoint, WorkflowCheckpoint.fromJson(std.testing.allocator, "{\"nope\":true}"));
    try std.testing.expectError(error.InvalidCheckpoint, WorkflowCheckpoint.fromJson(std.testing.allocator, "not json"));
    // An invalid scalar after a valid workflow id must not leak the id copy.
    try std.testing.expectError(error.InvalidCheckpoint, WorkflowCheckpoint.fromJson(std.testing.allocator, "{\"workflow_id\":\"x\",\"next_step_index\":-1,\"completed_steps\":0,\"total_steps\":1,\"updated_at_unix_ms\":0}"));
}

test "memory checkpoint store saves loads replaces and clears" {
    var raw = MemoryCheckpointStore.init(std.testing.allocator);
    defer raw.deinit();
    const store = raw.store();
    try std.testing.expectEqualStrings("memory", store.name());

    try store.save(std.testing.allocator, .{
        .workflow_id = "wf",
        .next_step_index = 1,
        .completed_steps = 1,
        .total_steps = 3,
        .last_output_json = "{\"ok\":true}",
    });

    var loaded = (try store.load(std.testing.allocator, "wf")).?;
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), loaded.next_step_index);
    try std.testing.expectEqualStrings("{\"ok\":true}", loaded.last_output_json.?);

    // Replacing the same workflow id keeps one entry.
    try store.save(std.testing.allocator, .{
        .workflow_id = "wf",
        .next_step_index = 2,
        .completed_steps = 2,
        .total_steps = 3,
    });
    try std.testing.expectEqual(@as(usize, 1), raw.entries.items.len);
    var replaced = (try store.load(std.testing.allocator, "wf")).?;
    defer replaced.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), replaced.next_step_index);
    try std.testing.expect(replaced.last_output_json == null);

    try store.clear(std.testing.allocator, "wf");
    try std.testing.expect((try store.load(std.testing.allocator, "wf")) == null);
    // Clearing a missing checkpoint is not an error.
    try store.clear(std.testing.allocator, "wf");
}

test "file checkpoint store persists across store instances" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/checkpoints", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);

    var writer = FileCheckpointStore.init(std.testing.allocator, std.testing.io, dir_path);
    defer writer.deinit();
    const writer_store = writer.store();
    try std.testing.expectEqualStrings("json-file", writer_store.name());

    try writer_store.save(std.testing.allocator, .{
        .workflow_id = "wf/persisted:with-slash",
        .next_step_index = 3,
        .completed_steps = 2,
        .total_steps = 4,
        .last_output_json = "{\"persisted\":true}",
        .updated_at_unix_ms = 42,
    });

    // A fresh store instance reads the same file back.
    var reader = FileCheckpointStore.init(std.testing.allocator, std.testing.io, dir_path);
    defer reader.deinit();
    var loaded = (try reader.store().load(std.testing.allocator, "wf/persisted:with-slash")).?;
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), loaded.next_step_index);
    try std.testing.expectEqual(@as(usize, 2), loaded.completed_steps);
    try std.testing.expectEqual(@as(usize, 4), loaded.total_steps);
    try std.testing.expectEqualStrings("{\"persisted\":true}", loaded.last_output_json.?);
    try std.testing.expectEqual(@as(i64, 42), loaded.updated_at_unix_ms);

    try std.testing.expect((try reader.store().load(std.testing.allocator, "unknown-workflow")) == null);

    try reader.store().clear(std.testing.allocator, "wf/persisted:with-slash");
    try std.testing.expect((try reader.store().load(std.testing.allocator, "wf/persisted:with-slash")) == null);
    // Clearing again is a no-op.
    try reader.store().clear(std.testing.allocator, "wf/persisted:with-slash");

    // A corrupt checkpoint file surfaces as InvalidCheckpoint instead of panicking.
    const corrupt_id = "wf/corrupt";
    var corrupt_hash: u64 = 1469598103934665603;
    for (corrupt_id) |byte| {
        corrupt_hash ^= byte;
        corrupt_hash *%= 1099511628211;
    }
    const corrupt_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/workflow-{x:0>16}.json", .{ dir_path, corrupt_hash });
    defer std.testing.allocator.free(corrupt_path);
    var corrupt_file = try std.Io.Dir.cwd().createFile(std.testing.io, corrupt_path, .{ .truncate = true });
    try corrupt_file.writeStreamingAll(std.testing.io, "not json");
    corrupt_file.close(std.testing.io);
    try std.testing.expectError(error.InvalidCheckpoint, reader.store().load(std.testing.allocator, corrupt_id));
}
