//! Durable append-only improvement ledger.
//!
//! Mirrors the durability parts of JiuwenSwarm's RSI pipeline without any
//! model calls: every run is recorded as JSON lines (`run.started`,
//! `proposal.evaluated`, `run.completed`, `run.paused`), so the improvement
//! history survives restarts and can be audited or reconciled.
//!
//! Recovery only appends `run.paused` markers for runs that never reached a
//! terminal entry. It never re-runs a learner or evaluator on its own.

const std = @import("std");

const max_file_bytes = 16 * 1024 * 1024;

/// Kind of ledger record.
pub const EntryKind = enum {
    run_started,
    proposal_evaluated,
    run_completed,
    run_paused,

    pub fn asText(self: EntryKind) []const u8 {
        return switch (self) {
            .run_started => "run.started",
            .proposal_evaluated => "proposal.evaluated",
            .run_completed => "run.completed",
            .run_paused => "run.paused",
        };
    }

    pub fn parse(text: []const u8) ?EntryKind {
        if (std.mem.eql(u8, text, "run.started")) return .run_started;
        if (std.mem.eql(u8, text, "proposal.evaluated")) return .proposal_evaluated;
        if (std.mem.eql(u8, text, "run.completed")) return .run_completed;
        if (std.mem.eql(u8, text, "run.paused")) return .run_paused;
        return null;
    }
};

/// One append-only ledger record. All text fields are owned by the entry.
pub const LedgerEntry = struct {
    kind: EntryKind,
    run_id: []const u8 = "",
    ts_unix_ms: i64 = 0,
    policy_version: []const u8 = "",
    round: usize = 0,
    proposal_id: []const u8 = "",
    source: []const u8 = "",
    change: []const u8 = "",
    target: []const u8 = "",
    metric: []const u8 = "",
    status: []const u8 = "",
    score: f64 = 0.0,
    reason: []const u8 = "",
    stop_reason: []const u8 = "",
    rounds: usize = 0,
    accepted_count: usize = 0,
    rejected_count: usize = 0,
    deferred_count: usize = 0,

    pub fn clone(self: LedgerEntry, allocator: std.mem.Allocator) !LedgerEntry {
        var cloned = LedgerEntry{ .kind = self.kind };
        errdefer cloned.deinit(allocator);
        cloned.run_id = try dupeNonEmpty(allocator, self.run_id);
        cloned.ts_unix_ms = self.ts_unix_ms;
        cloned.policy_version = try dupeNonEmpty(allocator, self.policy_version);
        cloned.round = self.round;
        cloned.proposal_id = try dupeNonEmpty(allocator, self.proposal_id);
        cloned.source = try dupeNonEmpty(allocator, self.source);
        cloned.change = try dupeNonEmpty(allocator, self.change);
        cloned.target = try dupeNonEmpty(allocator, self.target);
        cloned.metric = try dupeNonEmpty(allocator, self.metric);
        cloned.status = try dupeNonEmpty(allocator, self.status);
        cloned.score = self.score;
        cloned.reason = try dupeNonEmpty(allocator, self.reason);
        cloned.stop_reason = try dupeNonEmpty(allocator, self.stop_reason);
        cloned.rounds = self.rounds;
        cloned.accepted_count = self.accepted_count;
        cloned.rejected_count = self.rejected_count;
        cloned.deferred_count = self.deferred_count;
        return cloned;
    }

    pub fn deinit(self: *LedgerEntry, allocator: std.mem.Allocator) void {
        freeNonEmpty(allocator, self.run_id);
        freeNonEmpty(allocator, self.policy_version);
        freeNonEmpty(allocator, self.proposal_id);
        freeNonEmpty(allocator, self.source);
        freeNonEmpty(allocator, self.change);
        freeNonEmpty(allocator, self.target);
        freeNonEmpty(allocator, self.metric);
        freeNonEmpty(allocator, self.status);
        freeNonEmpty(allocator, self.reason);
        freeNonEmpty(allocator, self.stop_reason);
    }
};

/// Errors returned by ledger operations.
pub const LedgerError = error{ StorageFailure, InvalidEntry } || std.mem.Allocator.Error;

/// Options for `recover`.
pub const RecoveryOptions = struct {
    /// Why an unfinished run was paused.
    reason: []const u8 = "interrupted",
};

/// Summary of one unfinished run reconciled by `recover`.
pub const RecoveredRun = struct {
    run_id: []const u8,
    proposals: usize = 0,
    rounds: usize = 0,
    accepted_count: usize = 0,
    rejected_count: usize = 0,
    deferred_count: usize = 0,

    pub fn deinit(self: *RecoveredRun, allocator: std.mem.Allocator) void {
        if (self.run_id.len > 0) allocator.free(self.run_id);
    }
};

/// Result of `recover`: runs found in the ledger plus unfinished runs that
/// were marked `run.paused`.
pub const RecoveryReport = struct {
    scanned_runs: usize = 0,
    paused_runs: []RecoveredRun = &.{},

    pub fn deinit(self: *RecoveryReport, allocator: std.mem.Allocator) void {
        for (self.paused_runs) |*run| run.deinit(allocator);
        if (self.paused_runs.len > 0) allocator.free(self.paused_runs);
    }
};

/// Append-only JSONL improvement ledger. The `path` is borrowed and must
/// outlive the ledger.
pub const Ledger = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8) Self {
        return .{ .allocator = allocator, .io = io, .path = path };
    }

    /// Append one record as a JSON line, creating the parent directory if
    /// needed. Existing content is never rewritten.
    ///
    /// This is a stateless positional write without file locking; callers
    /// must serialize concurrent writers (one ledger per writer or a shared
    /// single-writer owner).
    pub fn append(self: *Self, entry: LedgerEntry) LedgerError!void {
        const wire = WireEntry.fromEntry(entry);
        const json = try std.json.Stringify.valueAlloc(self.allocator, wire, .{});
        defer self.allocator.free(json);
        const line = try std.fmt.allocPrint(self.allocator, "{s}\n", .{json});
        defer self.allocator.free(line);

        const dir = std.Io.Dir.cwd();
        if (std.fs.path.dirname(self.path)) |parent| {
            if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
                dir.createDirPath(self.io, parent) catch return error.StorageFailure;
            }
        }

        var file = dir.createFile(self.io, self.path, .{ .truncate = false }) catch return error.StorageFailure;
        defer file.close(self.io);
        const stat = file.stat(self.io) catch return error.StorageFailure;
        file.writePositionalAll(self.io, line, stat.size) catch return error.StorageFailure;
        file.sync(self.io) catch return error.StorageFailure;
    }

    /// Load every entry, oldest first. A missing file yields an empty slice.
    /// Files larger than 16 MiB or unreadable files return
    /// `error.StorageFailure`.
    pub fn loadAll(self: *Self, allocator: std.mem.Allocator) LedgerError![]LedgerEntry {
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, self.path, self.allocator, std.Io.Limit.limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return try allocator.alloc(LedgerEntry, 0),
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StorageFailure,
        };
        defer self.allocator.free(data);

        var results: std.ArrayListUnmanaged(LedgerEntry) = .empty;
        errdefer {
            for (results.items) |*entry| entry.deinit(allocator);
            results.deinit(allocator);
        }

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;

            const parsed = std.json.parseFromSlice(WireEntry, allocator, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidEntry,
            };
            defer parsed.deinit();

            const kind = EntryKind.parse(parsed.value.kind) orelse return error.InvalidEntry;
            const borrowed = LedgerEntry{
                .kind = kind,
                .run_id = parsed.value.run_id,
                .ts_unix_ms = parsed.value.ts_unix_ms,
                .policy_version = parsed.value.policy_version,
                .round = parsed.value.round,
                .proposal_id = parsed.value.proposal_id,
                .source = parsed.value.source,
                .change = parsed.value.change,
                .target = parsed.value.target,
                .metric = parsed.value.metric,
                .status = parsed.value.status,
                .score = parsed.value.score,
                .reason = parsed.value.reason,
                .stop_reason = parsed.value.stop_reason,
                .rounds = parsed.value.rounds,
                .accepted_count = parsed.value.accepted_count,
                .rejected_count = parsed.value.rejected_count,
                .deferred_count = parsed.value.deferred_count,
            };
            const entry = try borrowed.clone(allocator);
            results.append(allocator, entry) catch |err| {
                var discarded = entry;
                discarded.deinit(allocator);
                return err;
            };
        }

        return try results.toOwnedSlice(allocator);
    }

    /// Reconcile runs that have a `run.started` entry but no terminal entry.
    ///
    /// Each unfinished run gets one `run.paused` record appended with
    /// `options.reason`; the function never re-runs work. Calling it again is
    /// idempotent because the paused marker makes the run terminal. If a
    /// storage failure interrupts recovery, markers already appended remain
    /// and the next call completes the remaining runs.
    pub fn recover(self: *Self, allocator: std.mem.Allocator, options: RecoveryOptions) LedgerError!RecoveryReport {
        const entries = try self.loadAll(allocator);
        defer {
            for (entries) |*entry| entry.deinit(allocator);
            allocator.free(entries);
        }

        const TrackedRun = struct {
            run_id: []const u8,
            active: bool = false,
            proposals: usize = 0,
            rounds: usize = 0,
            accepted_count: usize = 0,
            rejected_count: usize = 0,
            deferred_count: usize = 0,
        };

        var tracked: std.ArrayListUnmanaged(TrackedRun) = .empty;
        defer tracked.deinit(allocator);

        for (entries) |entry| {
            if (entry.run_id.len == 0) continue;
            var index: ?usize = null;
            for (tracked.items, 0..) |candidate, i| {
                if (std.mem.eql(u8, candidate.run_id, entry.run_id)) {
                    index = i;
                    break;
                }
            }
            if (index == null) {
                try tracked.append(allocator, .{ .run_id = entry.run_id });
                index = tracked.items.len - 1;
            }
            const run = &tracked.items[index.?];
            switch (entry.kind) {
                .run_started => {
                    run.active = true;
                },
                .proposal_evaluated => {
                    run.proposals += 1;
                    if (entry.round + 1 > run.rounds) run.rounds = entry.round + 1;
                    if (std.mem.eql(u8, entry.status, "accepted")) {
                        run.accepted_count += 1;
                    } else if (std.mem.eql(u8, entry.status, "rejected")) {
                        run.rejected_count += 1;
                    } else if (std.mem.eql(u8, entry.status, "deferred")) {
                        run.deferred_count += 1;
                    }
                },
                .run_completed => {
                    run.active = false;
                    run.rounds = entry.rounds;
                    run.accepted_count = entry.accepted_count;
                    run.rejected_count = entry.rejected_count;
                    run.deferred_count = entry.deferred_count;
                },
                .run_paused => {
                    run.active = false;
                },
            }
        }

        var paused: std.ArrayListUnmanaged(RecoveredRun) = .empty;
        errdefer {
            for (paused.items) |*run| run.deinit(allocator);
            paused.deinit(allocator);
        }

        for (tracked.items) |run| {
            if (!run.active) continue;
            const copied = try allocator.dupe(u8, run.run_id);
            var recovered = RecoveredRun{
                .run_id = copied,
                .proposals = run.proposals,
                .rounds = run.rounds,
                .accepted_count = run.accepted_count,
                .rejected_count = run.rejected_count,
                .deferred_count = run.deferred_count,
            };
            paused.append(allocator, recovered) catch |err| {
                recovered.deinit(allocator);
                return err;
            };
            self.append(.{
                .kind = .run_paused,
                .run_id = run.run_id,
                .reason = options.reason,
                .rounds = run.rounds,
                .accepted_count = run.accepted_count,
                .rejected_count = run.rejected_count,
                .deferred_count = run.deferred_count,
            }) catch |err| return err;
        }

        return .{
            .scanned_runs = tracked.items.len,
            .paused_runs = try paused.toOwnedSlice(allocator),
        };
    }
};

const WireEntry = struct {
    kind: []const u8,
    run_id: []const u8 = "",
    ts_unix_ms: i64 = 0,
    policy_version: []const u8 = "",
    round: usize = 0,
    proposal_id: []const u8 = "",
    source: []const u8 = "",
    change: []const u8 = "",
    target: []const u8 = "",
    metric: []const u8 = "",
    status: []const u8 = "",
    score: f64 = 0.0,
    reason: []const u8 = "",
    stop_reason: []const u8 = "",
    rounds: usize = 0,
    accepted_count: usize = 0,
    rejected_count: usize = 0,
    deferred_count: usize = 0,

    fn fromEntry(entry: LedgerEntry) WireEntry {
        return .{
            .kind = entry.kind.asText(),
            .run_id = entry.run_id,
            .ts_unix_ms = entry.ts_unix_ms,
            .policy_version = entry.policy_version,
            .round = entry.round,
            .proposal_id = entry.proposal_id,
            .source = entry.source,
            .change = entry.change,
            .target = entry.target,
            .metric = entry.metric,
            .status = entry.status,
            .score = entry.score,
            .reason = entry.reason,
            .stop_reason = entry.stop_reason,
            .rounds = entry.rounds,
            .accepted_count = entry.accepted_count,
            .rejected_count = entry.rejected_count,
            .deferred_count = entry.deferred_count,
        };
    }
};

fn dupeNonEmpty(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len == 0) return "";
    return allocator.dupe(u8, text);
}

fn freeNonEmpty(allocator: std.mem.Allocator, text: []const u8) void {
    if (text.len > 0) allocator.free(text);
}

fn freeEntries(allocator: std.mem.Allocator, entries: []LedgerEntry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

// ── Tests ────────────────────────────────────────────────────────────────────

fn tempPath(tmp: *std.testing.TmpDir, filename: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], filename });
}

test "ledger appends and reloads entries across instances" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "ledger.jsonl");
    defer std.testing.allocator.free(path);

    {
        var ledger = Ledger.init(std.testing.allocator, std.testing.io, path);
        try ledger.append(.{
            .kind = .run_started,
            .run_id = "run-1",
            .policy_version = "v2",
            .ts_unix_ms = 1000,
        });
        try ledger.append(.{
            .kind = .proposal_evaluated,
            .run_id = "run-1",
            .round = 0,
            .proposal_id = "r0-i0",
            .source = "tool.x success rate",
            .change = "continue using",
            .target = "tool.x",
            .metric = "success_rate",
            .status = "accepted",
            .score = 0.9,
            .reason = "test",
        });
        try ledger.append(.{
            .kind = .run_completed,
            .run_id = "run-1",
            .rounds = 1,
            .accepted_count = 1,
            .stop_reason = "target_reached",
        });

        const loaded = try ledger.loadAll(std.testing.allocator);
        defer freeEntries(std.testing.allocator, loaded);
        try std.testing.expectEqual(@as(usize, 3), loaded.len);
        try std.testing.expectEqual(EntryKind.proposal_evaluated, loaded[1].kind);
        try std.testing.expectEqualStrings("r0-i0", loaded[1].proposal_id);
        try std.testing.expectEqualStrings("target_reached", loaded[2].stop_reason);
    }

    {
        var ledger = Ledger.init(std.testing.allocator, std.testing.io, path);
        const loaded = try ledger.loadAll(std.testing.allocator);
        defer freeEntries(std.testing.allocator, loaded);
        try std.testing.expectEqual(@as(usize, 3), loaded.len);
        try std.testing.expectEqualStrings("run-1", loaded[0].run_id);
        try std.testing.expectEqualStrings("v2", loaded[0].policy_version);

        // A later run appends instead of overwriting.
        try ledger.append(.{ .kind = .run_started, .run_id = "run-2" });
        const after = try ledger.loadAll(std.testing.allocator);
        defer freeEntries(std.testing.allocator, after);
        try std.testing.expectEqual(@as(usize, 4), after.len);
        try std.testing.expectEqualStrings("run-2", after[3].run_id);
    }
}

test "ledger returns empty slice when the file does not exist" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "missing.jsonl");
    defer std.testing.allocator.free(path);

    var ledger = Ledger.init(std.testing.allocator, std.testing.io, path);
    const loaded = try ledger.loadAll(std.testing.allocator);
    defer std.testing.allocator.free(loaded);
    try std.testing.expectEqual(@as(usize, 0), loaded.len);
}

test "ledger rejects malformed JSON lines" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "bad.jsonl");
    defer std.testing.allocator.free(path);

    const dir = std.Io.Dir.cwd();
    const parent = std.fs.path.dirname(path).?;
    try dir.createDirPath(std.testing.io, parent);
    var file = try dir.createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "not json\n");

    var ledger = Ledger.init(std.testing.allocator, std.testing.io, path);
    try std.testing.expectError(error.InvalidEntry, ledger.loadAll(std.testing.allocator));
}

test "ledger recovery pauses unfinished runs exactly once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(&tmp, "recover.jsonl");
    defer std.testing.allocator.free(path);

    var ledger = Ledger.init(std.testing.allocator, std.testing.io, path);
    try ledger.append(.{ .kind = .run_started, .run_id = "active" });
    try ledger.append(.{
        .kind = .proposal_evaluated,
        .run_id = "active",
        .round = 0,
        .status = "accepted",
    });
    try ledger.append(.{
        .kind = .proposal_evaluated,
        .run_id = "active",
        .round = 1,
        .status = "rejected",
    });
    try ledger.append(.{ .kind = .run_started, .run_id = "done" });
    try ledger.append(.{
        .kind = .run_completed,
        .run_id = "done",
        .rounds = 2,
        .accepted_count = 1,
        .rejected_count = 1,
        .stop_reason = "rounds_exhausted",
    });

    var report = try ledger.recover(std.testing.allocator, .{ .reason = "restart" });
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), report.scanned_runs);
    try std.testing.expectEqual(@as(usize, 1), report.paused_runs.len);
    try std.testing.expectEqualStrings("active", report.paused_runs[0].run_id);
    try std.testing.expectEqual(@as(usize, 2), report.paused_runs[0].proposals);
    try std.testing.expectEqual(@as(usize, 2), report.paused_runs[0].rounds);
    try std.testing.expectEqual(@as(usize, 1), report.paused_runs[0].accepted_count);
    try std.testing.expectEqual(@as(usize, 1), report.paused_runs[0].rejected_count);

    const loaded = try ledger.loadAll(std.testing.allocator);
    defer freeEntries(std.testing.allocator, loaded);
    try std.testing.expectEqual(@as(usize, 6), loaded.len);
    try std.testing.expectEqual(EntryKind.run_paused, loaded[5].kind);
    try std.testing.expectEqualStrings("restart", loaded[5].reason);

    // A second recovery sees the paused marker and does nothing.
    var second = try ledger.recover(std.testing.allocator, .{});
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), second.paused_runs.len);
    const after = try ledger.loadAll(std.testing.allocator);
    defer freeEntries(std.testing.allocator, after);
    try std.testing.expectEqual(@as(usize, 6), after.len);
}
