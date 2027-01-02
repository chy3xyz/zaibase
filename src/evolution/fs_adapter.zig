//! Filesystem adapters for the evolution subsystem.
//!
//! `FileTreeSnapshot` captures a directory tree into a snapshot directory and
//! restores it later using only the `effects.FileSystem` abstraction. Both
//! directions validate the complete source/destination trees before mutating
//! anything, reject symlinks and non-file/non-directory entries, enforce entry,
//! depth and byte limits, and skip excluded names/prefixes on both sides so
//! excluded files (for example judge transcripts) are never copied or deleted.
//!
//! `BlindMaterialAdapter` turns baseline/candidate case outputs into a blind
//! review tree. Each judge receives `output_root/j<n>/<case>/A` and `.../B`
//! directories mapped through a `pairwise.PairingPlan`; the secret key JSON is
//! written separately (outside the output root), and configured path strings
//! are redacted from copied file bytes. The adapter only uses single-file
//! atomic replacement; it does not provide whole-tree transactionality, and
//! `effects.FileSystem` has no directory-removal call, so extra destination
//! directories can remain as empty directories after restore/overwrite.

const std = @import("std");
const effects = @import("../effects/root.zig");
const pairwise = @import("pairwise.zig");

/// Default exclusions for blind material generation. Matches any path
/// component name while copying baseline/candidate case outputs.
pub const defaultBlindExcludeNames: []const []const u8 = &.{
    ".git",
    "__pycache__",
    "transcript.md",
};

/// Options shared by snapshot capture and restore.
pub const SnapshotOptions = struct {
    /// Entry basenames to ignore at any depth. Ignored entries are neither
    /// copied nor removed on either side of the operation.
    exclude_names: []const []const u8 = &.{},
    /// Relative path prefixes to ignore. A prefix matches a path exactly or as
    /// an ancestor directory (for example `docs/private` matches
    /// `docs/private/secret.txt`).
    exclude_prefixes: []const []const u8 = &.{},
    /// Maximum included entries (files + directories) in each traversed tree.
    max_entries: usize = 4096,
    /// Maximum path component depth below a root (root files have depth 1).
    max_depth: usize = 64,
    /// Maximum size of one file in bytes (inclusive). Larger files fail with
    /// `error.FileTooLarge`.
    max_file_bytes: usize = 8 * 1024 * 1024,
    /// Maximum total file bytes read into memory. For blind material
    /// generation this budget is shared across all baseline/candidate cases.
    max_total_bytes: usize = 64 * 1024 * 1024,
};

/// Result of capturing a source tree into a snapshot root.
pub const SnapshotReport = struct {
    files: usize = 0,
    directories: usize = 0,
    bytes: usize = 0,
    files_written: usize = 0,
    files_unchanged: usize = 0,
    files_removed: usize = 0,
    directories_created: usize = 0,
    bytes_written: usize = 0,
};

/// Result of restoring a snapshot root into a target tree.
pub const RestoreReport = struct {
    files: usize = 0,
    directories: usize = 0,
    bytes: usize = 0,
    files_written: usize = 0,
    files_unchanged: usize = 0,
    files_removed: usize = 0,
    directories_created: usize = 0,
    bytes_written: usize = 0,
};

/// Named errors for snapshot capture/restore.
pub const SnapshotError = error{
    InvalidPath,
    RootOverlap,
    SourceMissing,
    SnapshotMissing,
    PathConflict,
    InvalidEntryName,
    DuplicateEntry,
    UnsupportedEntry,
    TooManyEntries,
    DepthLimitExceeded,
    FileTooLarge,
    TotalBytesExceeded,
    StorageFailure,
} || std.mem.Allocator.Error;

/// Capture and restore directory trees through `effects.FileSystem`.
///
/// Only single-file writes are atomic (`atomicWriteFile`). Restore/capture is
/// not a whole-tree transaction: a mid-operation filesystem failure can leave
/// a partially updated tree. Extra destination directories are never removed
/// because the filesystem interface has no directory deletion call; only extra
/// files are deleted, so stale empty directories may remain.
pub const FileTreeSnapshot = struct {
    fs: effects.FileSystem,

    pub fn init(fs: effects.FileSystem) FileTreeSnapshot {
        return .{ .fs = fs };
    }

    /// Synchronize `source_root` into `snapshot_root`.
    ///
    /// Source files are copied/updated atomically, unchanged snapshot files are
    /// left untouched, and snapshot files that no longer exist in the source
    /// are removed. Excluded entries are ignored on both sides.
    pub fn capture(
        self: FileTreeSnapshot,
        allocator: std.mem.Allocator,
        source_root: []const u8,
        snapshot_root: []const u8,
        options: SnapshotOptions,
    ) SnapshotError!SnapshotReport {
        try validateRootPair(allocator, source_root, snapshot_root);

        if ((try directoryEntryCount(self.fs, allocator, source_root)) == null) {
            return error.SourceMissing;
        }

        var source_manifest = Manifest{};
        defer source_manifest.deinit(allocator);
        try collectTree(self.fs, allocator, &source_manifest, source_root, options, true);
        try source_manifest.finalize();

        var existing = Manifest{};
        defer existing.deinit(allocator);
        const snapshot_exists = (try directoryEntryCount(self.fs, allocator, snapshot_root)) != null;
        if (snapshot_exists) {
            try collectTree(self.fs, allocator, &existing, snapshot_root, options, false);
            try existing.finalize();
        }

        // Full preflight: conflicts and content comparisons happen before any
        // makePath/atomicWriteFile/deleteFile call.
        for (source_manifest.entries.items) |*entry| {
            const previous = existing.find(entry.rel_path);
            if (previous) |old| {
                if (old.kind != entry.kind) return error.PathConflict;
            }
            if (entry.kind != .file) continue;
            var same = false;
            if (previous) |old| {
                if (old.kind == .file) {
                    const old_path = try joinPath(allocator, snapshot_root, entry.rel_path);
                    defer allocator.free(old_path);
                    const outcome = try readFileOutcome(self.fs, allocator, old_path, options.max_file_bytes);
                    switch (outcome) {
                        .missing, .too_large => same = false,
                        .data => |old_bytes| {
                            defer allocator.free(old_bytes);
                            same = std.mem.eql(u8, old_bytes, entry.bytes.?);
                        },
                    }
                }
            }
            entry.needs_write = !same;
        }

        if (!snapshot_exists) {
            self.fs.makePath(snapshot_root) catch |err| return mapFsError(err);
        }

        var report = SnapshotReport{
            .files = source_manifest.file_count,
            .directories = source_manifest.dir_count,
            .bytes = source_manifest.total_bytes,
        };

        for (source_manifest.entries.items) |entry| {
            if (entry.kind != .directory) continue;
            if (existing.find(entry.rel_path) != null) continue;
            const dir_path = try joinPath(allocator, snapshot_root, entry.rel_path);
            defer allocator.free(dir_path);
            self.fs.makePath(dir_path) catch |err| return mapFsError(err);
            report.directories_created += 1;
        }

        for (source_manifest.entries.items) |entry| {
            if (entry.kind != .file) continue;
            if (!entry.needs_write) {
                report.files_unchanged += 1;
                continue;
            }
            const data = entry.bytes.?;
            const file_path = try joinPath(allocator, snapshot_root, entry.rel_path);
            defer allocator.free(file_path);
            self.fs.atomicWriteFile(file_path, data) catch |err| return mapFsError(err);
            report.files_written += 1;
            report.bytes_written += data.len;
        }

        for (existing.entries.items) |entry| {
            if (entry.kind != .file) continue;
            if (source_manifest.find(entry.rel_path) != null) continue;
            const file_path = try joinPath(allocator, snapshot_root, entry.rel_path);
            defer allocator.free(file_path);
            self.fs.deleteFile(file_path) catch |err| return mapFsError(err);
            report.files_removed += 1;
        }

        return report;
    }

    /// Restore `snapshot_root` into `target_root`.
    ///
    /// Snapshot files are written atomically, unchanged target files are left
    /// untouched, and extra target files are removed. Excluded entries are
    /// ignored on both sides so excluded target files are preserved. Target
    /// directories that do not exist in the snapshot remain (empty directories
    /// cannot be removed through `effects.FileSystem`).
    pub fn restore(
        self: FileTreeSnapshot,
        allocator: std.mem.Allocator,
        snapshot_root: []const u8,
        target_root: []const u8,
        options: SnapshotOptions,
    ) SnapshotError!RestoreReport {
        try validateRootPair(allocator, snapshot_root, target_root);

        if ((try directoryEntryCount(self.fs, allocator, snapshot_root)) == null) {
            return error.SnapshotMissing;
        }

        var snapshot_manifest = Manifest{};
        defer snapshot_manifest.deinit(allocator);
        try collectTree(self.fs, allocator, &snapshot_manifest, snapshot_root, options, true);
        try snapshot_manifest.finalize();

        var existing = Manifest{};
        defer existing.deinit(allocator);
        const target_exists = (try directoryEntryCount(self.fs, allocator, target_root)) != null;
        if (target_exists) {
            try collectTree(self.fs, allocator, &existing, target_root, options, false);
            try existing.finalize();
        }

        // Full preflight before any target mutation.
        for (snapshot_manifest.entries.items) |*entry| {
            const previous = existing.find(entry.rel_path);
            if (previous) |old| {
                if (old.kind != entry.kind) return error.PathConflict;
            }
            if (entry.kind != .file) continue;
            var same = false;
            if (previous) |old| {
                if (old.kind == .file) {
                    const old_path = try joinPath(allocator, target_root, entry.rel_path);
                    defer allocator.free(old_path);
                    const outcome = try readFileOutcome(self.fs, allocator, old_path, options.max_file_bytes);
                    switch (outcome) {
                        .missing, .too_large => same = false,
                        .data => |old_bytes| {
                            defer allocator.free(old_bytes);
                            same = std.mem.eql(u8, old_bytes, entry.bytes.?);
                        },
                    }
                }
            }
            entry.needs_write = !same;
        }

        if (!target_exists) {
            self.fs.makePath(target_root) catch |err| return mapFsError(err);
        }

        var report = RestoreReport{
            .files = snapshot_manifest.file_count,
            .directories = snapshot_manifest.dir_count,
            .bytes = snapshot_manifest.total_bytes,
        };

        for (snapshot_manifest.entries.items) |entry| {
            if (entry.kind != .directory) continue;
            if (existing.find(entry.rel_path) != null) continue;
            const dir_path = try joinPath(allocator, target_root, entry.rel_path);
            defer allocator.free(dir_path);
            self.fs.makePath(dir_path) catch |err| return mapFsError(err);
            report.directories_created += 1;
        }

        for (snapshot_manifest.entries.items) |entry| {
            if (entry.kind != .file) continue;
            if (!entry.needs_write) {
                report.files_unchanged += 1;
                continue;
            }
            const data = entry.bytes.?;
            const file_path = try joinPath(allocator, target_root, entry.rel_path);
            defer allocator.free(file_path);
            self.fs.atomicWriteFile(file_path, data) catch |err| return mapFsError(err);
            report.files_written += 1;
            report.bytes_written += data.len;
        }

        for (existing.entries.items) |entry| {
            if (entry.kind != .file) continue;
            if (snapshot_manifest.find(entry.rel_path) != null) continue;
            const file_path = try joinPath(allocator, target_root, entry.rel_path);
            defer allocator.free(file_path);
            self.fs.deleteFile(file_path) catch |err| return mapFsError(err);
            report.files_removed += 1;
        }

        return report;
    }
};

/// Options for generating blind review materials.
pub const BlindMaterialOptions = struct {
    cases: []const pairwise.EvalCase,
    plan: *const pairwise.PairingPlan,
    baseline_root: []const u8,
    candidate_root: []const u8,
    output_root: []const u8,
    /// Secret pairing key path. Must stay outside `output_root` and outside
    /// the baseline/candidate roots.
    key_path: []const u8,
    /// Basenames excluded from copied case trees. Defaults to `.git`,
    /// `__pycache__` and `transcript.md`.
    exclude_names: []const []const u8 = defaultBlindExcludeNames,
    exclude_prefixes: []const []const u8 = &.{},
    /// Extra path strings to redact from copied file bytes in addition to
    /// `baseline_root` and `candidate_root`.
    redact_paths: []const []const u8 = &.{},
    redaction_marker: []const u8 = "<dir>",
    /// Clear existing files under `output_root` before writing. When false, a
    /// non-empty output root fails with `error.OutputExists`.
    overwrite: bool = false,
    max_entries: usize = 4096,
    max_depth: usize = 64,
    max_file_bytes: usize = 8 * 1024 * 1024,
    max_total_bytes: usize = 64 * 1024 * 1024,
};

/// Result of generating blind review materials.
pub const BlindMaterialReport = struct {
    judges: usize = 0,
    cases: usize = 0,
    /// Total file copies written across all judge/case/A-B directories.
    files_copied: usize = 0,
    bytes_written: usize = 0,
    /// Number of copied files whose bytes changed because a path was redacted.
    redacted_files: usize = 0,
};

/// Named errors for blind material generation.
pub const BlindMaterialError = SnapshotError || error{
    InvalidPlan,
    NoCases,
    InvalidCaseId,
    DuplicateCaseId,
    NoJudges,
    KeyInsideOutput,
    KeyConflict,
    OutputExists,
    MissingCaseOutput,
    EmptyCaseOutput,
};

/// Generates judge-visible blind material trees from baseline/candidate outputs.
///
/// Layout: `output_root/j<1-based judge>/<case id>/<A|B>/<relative file>`.
/// The key JSON maps each judge and case to `{"A":"baseline"|"candidate",...}`.
/// All validation (plan/case/root/key checks, case tree reading and output
/// conflict detection) completes before existing output is cleared or any file
/// is written. Only single-file writes are atomic; key writing happens after
/// the material tree and is not part of a whole-tree transaction.
pub const BlindMaterialAdapter = struct {
    fs: effects.FileSystem,

    pub fn init(fs: effects.FileSystem) BlindMaterialAdapter {
        return .{ .fs = fs };
    }

    pub fn generate(
        self: BlindMaterialAdapter,
        allocator: std.mem.Allocator,
        options: BlindMaterialOptions,
    ) BlindMaterialError!BlindMaterialReport {
        if (options.baseline_root.len == 0 or options.candidate_root.len == 0 or
            options.output_root.len == 0 or options.key_path.len == 0)
        {
            return error.InvalidPath;
        }
        if (options.cases.len == 0) return error.NoCases;
        if (options.plan.judge_count == 0) return error.NoJudges;
        if (options.plan.case_count != options.cases.len) return error.InvalidPlan;

        for (options.cases, 0..) |case, index| {
            if (!isSafeComponent(case.id)) return error.InvalidCaseId;
            for (options.cases[0..index]) |previous| {
                if (std.mem.eql(u8, previous.id, case.id)) return error.DuplicateCaseId;
            }
        }
        for (0..options.plan.judge_count) |judge_index| {
            for (0..options.cases.len) |case_index| {
                if (options.plan.orderFor(judge_index, case_index) == null) return error.InvalidPlan;
            }
        }

        if (try pathsOverlap(allocator, options.baseline_root, options.candidate_root)) return error.RootOverlap;
        if (try pathsOverlap(allocator, options.output_root, options.baseline_root)) return error.RootOverlap;
        if (try pathsOverlap(allocator, options.output_root, options.candidate_root)) return error.RootOverlap;
        if (try pairwise.keyPathInsideOutput(allocator, options.output_root, options.key_path)) return error.KeyInsideOutput;
        if (try pairwise.keyPathInsideOutput(allocator, options.key_path, options.output_root)) return error.KeyConflict;
        if (try pathsOverlap(allocator, options.baseline_root, options.key_path)) return error.KeyConflict;
        if (try pathsOverlap(allocator, options.candidate_root, options.key_path)) return error.KeyConflict;

        var output_existing = Manifest{};
        defer output_existing.deinit(allocator);
        const output_entry_count = try directoryEntryCount(self.fs, allocator, options.output_root);
        if (output_entry_count) |count| {
            if (count > 0 and !options.overwrite) return error.OutputExists;
            if (count > 0) {
                const output_options = SnapshotOptions{
                    .max_entries = options.max_entries,
                    .max_depth = options.max_depth,
                    .max_file_bytes = options.max_file_bytes,
                    .max_total_bytes = options.max_total_bytes,
                };
                try collectTree(self.fs, allocator, &output_existing, options.output_root, output_options, false);
                try output_existing.finalize();
            }
        }

        const materials = try allocator.alloc(CaseMaterial, options.cases.len);
        for (materials) |*material| material.* = .{};
        defer {
            for (materials) |*material| {
                material.baseline.deinit(allocator);
                material.candidate.deinit(allocator);
            }
            allocator.free(materials);
        }

        var used_bytes: usize = 0;
        for (options.cases, 0..) |case, case_index| {
            const baseline_case = try joinPath(allocator, options.baseline_root, case.id);
            defer allocator.free(baseline_case);
            const candidate_case = try joinPath(allocator, options.candidate_root, case.id);
            defer allocator.free(candidate_case);
            try collectBlindCase(self.fs, allocator, &materials[case_index].baseline, baseline_case, options, &used_bytes);
            try collectBlindCase(self.fs, allocator, &materials[case_index].candidate, candidate_case, options, &used_bytes);
        }

        try checkOutputConflicts(allocator, options, materials, &output_existing);

        const key_json = try renderKeyJson(allocator, options.cases, options.plan);
        defer allocator.free(key_json);

        var redactor = try Redactor.init(allocator, options);
        defer redactor.deinit(allocator);

        if (output_existing.entries.items.len > 0) {
            for (output_existing.entries.items) |entry| {
                if (entry.kind != .file) continue;
                const file_path = try joinPath(allocator, options.output_root, entry.rel_path);
                defer allocator.free(file_path);
                self.fs.deleteFile(file_path) catch |err| return mapFsError(err);
            }
        }

        var report = BlindMaterialReport{
            .judges = options.plan.judge_count,
            .cases = options.cases.len,
        };

        for (0..options.plan.judge_count) |judge_index| {
            var judge_buffer: [32]u8 = undefined;
            const judge_name = std.fmt.bufPrint(&judge_buffer, "j{d}", .{judge_index + 1}) catch unreachable;
            for (options.cases, 0..) |case, case_index| {
                const order = options.plan.orderFor(judge_index, case_index) orelse return error.InvalidPlan;
                const a_manifest = if (order == .baseline_as_a) &materials[case_index].baseline else &materials[case_index].candidate;
                const b_manifest = if (order == .baseline_as_a) &materials[case_index].candidate else &materials[case_index].baseline;
                const sides = [_]SideMaterial{
                    .{ .label = "A", .manifest = a_manifest },
                    .{ .label = "B", .manifest = b_manifest },
                };
                for (sides) |side| {
                    const side_root = try joinFour(allocator, options.output_root, judge_name, case.id, side.label);
                    defer allocator.free(side_root);
                    self.fs.makePath(side_root) catch |err| return mapFsError(err);
                    for (side.manifest.entries.items) |entry| {
                        if (entry.kind != .directory) continue;
                        const dir_path = try joinPath(allocator, side_root, entry.rel_path);
                        defer allocator.free(dir_path);
                        self.fs.makePath(dir_path) catch |err| return mapFsError(err);
                    }
                    for (side.manifest.entries.items) |entry| {
                        if (entry.kind != .file) continue;
                        const source_bytes = entry.bytes.?;
                        const redacted = try redactor.apply(allocator, source_bytes, options.redaction_marker);
                        defer allocator.free(redacted.bytes);
                        const out_path = try joinPath(allocator, side_root, entry.rel_path);
                        defer allocator.free(out_path);
                        self.fs.atomicWriteFile(out_path, redacted.bytes) catch |err| return mapFsError(err);
                        report.files_copied += 1;
                        report.bytes_written += redacted.bytes.len;
                        if (redacted.redacted) report.redacted_files += 1;
                    }
                }
            }
        }

        if (std.fs.path.dirname(options.key_path)) |key_dir| {
            if (key_dir.len > 0 and !std.mem.eql(u8, key_dir, ".")) {
                self.fs.makePath(key_dir) catch |err| return mapFsError(err);
            }
        }
        self.fs.atomicWriteFile(options.key_path, key_json) catch |err| return mapFsError(err);

        return report;
    }
};

const EntryKind = enum { file, directory };

const ManifestEntry = struct {
    kind: EntryKind,
    rel_path: []u8,
    bytes: ?[]u8 = null,
    needs_write: bool = true,
};

const Manifest = struct {
    entries: std.ArrayListUnmanaged(ManifestEntry) = .empty,
    file_count: usize = 0,
    dir_count: usize = 0,
    total_bytes: usize = 0,

    fn deinit(self: *Manifest, allocator: std.mem.Allocator) void {
        for (self.entries.items) |*entry| {
            allocator.free(entry.rel_path);
            if (entry.bytes) |bytes| allocator.free(bytes);
        }
        self.entries.deinit(allocator);
        self.entries = .empty;
        self.file_count = 0;
        self.dir_count = 0;
        self.total_bytes = 0;
    }

    fn finalize(self: *Manifest) SnapshotError!void {
        std.mem.sort(ManifestEntry, self.entries.items, {}, struct {
            fn lessThan(_: void, a: ManifestEntry, b: ManifestEntry) bool {
                return std.mem.lessThan(u8, a.rel_path, b.rel_path);
            }
        }.lessThan);

        self.file_count = 0;
        self.dir_count = 0;
        for (self.entries.items, 0..) |entry, index| {
            if (index > 0 and std.mem.eql(u8, self.entries.items[index - 1].rel_path, entry.rel_path)) {
                return error.DuplicateEntry;
            }
            switch (entry.kind) {
                .file => self.file_count += 1,
                .directory => self.dir_count += 1,
            }
        }
    }

    fn find(self: *const Manifest, rel_path: []const u8) ?*const ManifestEntry {
        var low: usize = 0;
        var high: usize = self.entries.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const entry = &self.entries.items[mid];
            switch (std.mem.order(u8, entry.rel_path, rel_path)) {
                .lt => low = mid + 1,
                .gt => high = mid,
                .eq => return entry,
            }
        }
        return null;
    }
};

const CaseMaterial = struct {
    baseline: Manifest = .{},
    candidate: Manifest = .{},
};

const SideMaterial = struct {
    label: []const u8,
    manifest: *const Manifest,
};

const ReadOutcome = union(enum) {
    data: []u8,
    missing,
    too_large,
};

const RedactionResult = struct {
    bytes: []u8,
    redacted: bool,
};

const Redactor = struct {
    needles: std.ArrayListUnmanaged([]u8) = .empty,

    fn init(allocator: std.mem.Allocator, options: BlindMaterialOptions) std.mem.Allocator.Error!Redactor {
        var self = Redactor{};
        errdefer self.deinit(allocator);
        try self.addPathVariants(allocator, options.baseline_root);
        try self.addPathVariants(allocator, options.candidate_root);
        for (options.redact_paths) |path| try self.addPathVariants(allocator, path);
        std.mem.sort([]u8, self.needles.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                if (a.len != b.len) return a.len > b.len;
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return self;
    }

    fn deinit(self: *Redactor, allocator: std.mem.Allocator) void {
        for (self.needles.items) |needle| allocator.free(needle);
        self.needles.deinit(allocator);
        self.needles = .empty;
    }

    fn addPathVariants(self: *Redactor, allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!void {
        if (path.len == 0) return;
        try self.addNeedle(allocator, path);

        var json_buffer: std.ArrayListUnmanaged(u8) = .empty;
        defer json_buffer.deinit(allocator);
        try json_buffer.print(allocator, "{f}", .{std.json.fmt(path, .{})});
        if (json_buffer.items.len >= 2) {
            const escaped = json_buffer.items[1 .. json_buffer.items.len - 1];
            if (!std.mem.eql(u8, escaped, path)) try self.addNeedle(allocator, escaped);
        }

        var encoded_upper: std.ArrayListUnmanaged(u8) = .empty;
        defer encoded_upper.deinit(allocator);
        var encoded_lower: std.ArrayListUnmanaged(u8) = .empty;
        defer encoded_lower.deinit(allocator);
        const hex_upper = "0123456789ABCDEF";
        const hex_lower = "0123456789abcdef";
        for (path) |byte| {
            const unreserved = (byte >= 'A' and byte <= 'Z') or
                (byte >= 'a' and byte <= 'z') or
                (byte >= '0' and byte <= '9') or
                byte == '-' or byte == '_' or byte == '.' or byte == '~';
            if (unreserved) {
                try encoded_upper.append(allocator, byte);
                try encoded_lower.append(allocator, byte);
            } else {
                try encoded_upper.append(allocator, '%');
                try encoded_upper.append(allocator, hex_upper[byte >> 4]);
                try encoded_upper.append(allocator, hex_upper[byte & 0x0f]);
                try encoded_lower.append(allocator, '%');
                try encoded_lower.append(allocator, hex_lower[byte >> 4]);
                try encoded_lower.append(allocator, hex_lower[byte & 0x0f]);
            }
        }
        if (!std.mem.eql(u8, encoded_upper.items, path)) {
            try self.addNeedle(allocator, encoded_upper.items);
        }
        if (!std.mem.eql(u8, encoded_lower.items, path)) {
            try self.addNeedle(allocator, encoded_lower.items);
        }
    }

    fn addNeedle(self: *Redactor, allocator: std.mem.Allocator, needle: []const u8) std.mem.Allocator.Error!void {
        if (needle.len == 0) return;
        for (self.needles.items) |existing| {
            if (std.mem.eql(u8, existing, needle)) return;
        }
        const copy = try allocator.dupe(u8, needle);
        self.needles.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };
    }

    fn apply(
        self: *const Redactor,
        allocator: std.mem.Allocator,
        input: []const u8,
        marker: []const u8,
    ) std.mem.Allocator.Error!RedactionResult {
        var output: std.ArrayListUnmanaged(u8) = .empty;
        errdefer output.deinit(allocator);
        var changed = false;
        var index: usize = 0;
        while (index < input.len) {
            var matched: ?[]const u8 = null;
            for (self.needles.items) |needle| {
                if (needle[0] != input[index]) continue;
                if (index + needle.len > input.len) continue;
                if (std.mem.eql(u8, input[index .. index + needle.len], needle)) {
                    matched = needle;
                    break;
                }
            }
            if (matched) |needle| {
                try output.appendSlice(allocator, marker);
                index += needle.len;
                changed = true;
            } else {
                try output.append(allocator, input[index]);
                index += 1;
            }
        }
        return .{ .bytes = try output.toOwnedSlice(allocator), .redacted = changed };
    }
};

fn collectTree(
    fs: effects.FileSystem,
    allocator: std.mem.Allocator,
    manifest: *Manifest,
    root_path: []const u8,
    options: SnapshotOptions,
    read_files: bool,
) SnapshotError!void {
    try collectDirectory(fs, allocator, manifest, root_path, "", 0, options, read_files);
}

fn collectDirectory(
    fs: effects.FileSystem,
    allocator: std.mem.Allocator,
    manifest: *Manifest,
    dir_path: []const u8,
    rel_dir: []const u8,
    depth: usize,
    options: SnapshotOptions,
    read_files: bool,
) SnapshotError!void {
    const entries = fs.listDir(allocator, dir_path) catch |err| return mapFsError(err);
    defer freeFsEntries(allocator, entries);
    std.mem.sort(effects.FsEntry, entries, {}, lessThanFsEntry);

    for (entries) |entry| {
        try validateEntryName(entry.name);
        const rel_path = if (rel_dir.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try joinPath(allocator, rel_dir, entry.name);

        if (isExcluded(rel_path, entry.name, options)) {
            allocator.free(rel_path);
            continue;
        }

        const child_depth = depth + 1;
        if (child_depth > options.max_depth) {
            allocator.free(rel_path);
            return error.DepthLimitExceeded;
        }
        if (manifest.entries.items.len >= options.max_entries) {
            allocator.free(rel_path);
            return error.TooManyEntries;
        }

        switch (entry.kind) {
            .directory => {
                const child_path = joinPath(allocator, dir_path, entry.name) catch |err| {
                    allocator.free(rel_path);
                    return err;
                };
                defer allocator.free(child_path);
                manifest.entries.append(allocator, .{ .kind = .directory, .rel_path = rel_path }) catch |err| {
                    allocator.free(rel_path);
                    return err;
                };
                try collectDirectory(fs, allocator, manifest, child_path, rel_path, child_depth, options, read_files);
            },
            .file => {
                const full_path = joinPath(allocator, dir_path, entry.name) catch |err| {
                    allocator.free(rel_path);
                    return err;
                };
                defer allocator.free(full_path);
                if (read_files) {
                    const outcome = readFileOutcome(fs, allocator, full_path, options.max_file_bytes) catch |err| {
                        allocator.free(rel_path);
                        return err;
                    };
                    const data = switch (outcome) {
                        .data => |bytes| bytes,
                        .missing => {
                            allocator.free(rel_path);
                            return error.StorageFailure;
                        },
                        .too_large => {
                            allocator.free(rel_path);
                            return error.FileTooLarge;
                        },
                    };
                    if (data.len > options.max_total_bytes or
                        manifest.total_bytes > options.max_total_bytes - data.len)
                    {
                        allocator.free(data);
                        allocator.free(rel_path);
                        return error.TotalBytesExceeded;
                    }
                    manifest.entries.append(allocator, .{
                        .kind = .file,
                        .rel_path = rel_path,
                        .bytes = data,
                    }) catch |err| {
                        allocator.free(data);
                        allocator.free(rel_path);
                        return err;
                    };
                    manifest.total_bytes += data.len;
                } else {
                    manifest.entries.append(allocator, .{ .kind = .file, .rel_path = rel_path }) catch |err| {
                        allocator.free(rel_path);
                        return err;
                    };
                }
            },
            .sym_link, .other => {
                allocator.free(rel_path);
                return error.UnsupportedEntry;
            },
        }
    }
}

fn collectBlindCase(
    fs: effects.FileSystem,
    allocator: std.mem.Allocator,
    manifest: *Manifest,
    dir_path: []const u8,
    options: BlindMaterialOptions,
    used_bytes: *usize,
) BlindMaterialError!void {
    const entry_count = directoryEntryCount(fs, allocator, dir_path) catch |err| switch (err) {
        error.InvalidPath => return error.MissingCaseOutput,
        else => return err,
    };
    if (entry_count == null) return error.MissingCaseOutput;
    if (used_bytes.* > options.max_total_bytes) return error.TotalBytesExceeded;

    const tree_options = SnapshotOptions{
        .exclude_names = options.exclude_names,
        .exclude_prefixes = options.exclude_prefixes,
        .max_entries = options.max_entries,
        .max_depth = options.max_depth,
        .max_file_bytes = options.max_file_bytes,
        .max_total_bytes = options.max_total_bytes - used_bytes.*,
    };
    try collectTree(fs, allocator, manifest, dir_path, tree_options, true);
    try manifest.finalize();
    if (manifest.file_count == 0) return error.EmptyCaseOutput;
    used_bytes.* += manifest.total_bytes;
}

fn checkOutputConflicts(
    allocator: std.mem.Allocator,
    options: BlindMaterialOptions,
    materials: []const CaseMaterial,
    output_existing: *const Manifest,
) BlindMaterialError!void {
    if (output_existing.entries.items.len == 0) return;
    for (0..options.plan.judge_count) |judge_index| {
        var judge_buffer: [32]u8 = undefined;
        const judge_name = std.fmt.bufPrint(&judge_buffer, "j{d}", .{judge_index + 1}) catch unreachable;
        for (options.cases, 0..) |case, case_index| {
            const order = options.plan.orderFor(judge_index, case_index) orelse return error.InvalidPlan;
            const a_manifest = if (order == .baseline_as_a) &materials[case_index].baseline else &materials[case_index].candidate;
            const b_manifest = if (order == .baseline_as_a) &materials[case_index].candidate else &materials[case_index].baseline;
            const sides = [_]SideMaterial{
                .{ .label = "A", .manifest = a_manifest },
                .{ .label = "B", .manifest = b_manifest },
            };
            for (sides) |side| {
                for (side.manifest.entries.items) |entry| {
                    if (entry.kind != .file) continue;
                    const rel_path = try joinFour(allocator, judge_name, case.id, side.label, entry.rel_path);
                    defer allocator.free(rel_path);
                    if (output_existing.find(rel_path)) |existing| {
                        if (existing.kind == .directory) return error.PathConflict;
                    }
                }
            }
        }
    }
}

fn renderKeyJson(
    allocator: std.mem.Allocator,
    cases: []const pairwise.EvalCase,
    plan: *const pairwise.PairingPlan,
) BlindMaterialError![]u8 {
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(allocator);
    try buffer.append(allocator, '{');
    for (0..plan.judge_count) |judge_index| {
        if (judge_index > 0) try buffer.append(allocator, ',');
        var judge_buffer: [32]u8 = undefined;
        const judge_name = std.fmt.bufPrint(&judge_buffer, "j{d}", .{judge_index + 1}) catch unreachable;
        try buffer.print(allocator, "{f}:", .{std.json.fmt(judge_name, .{})});
        try buffer.append(allocator, '{');
        for (cases, 0..) |case, case_index| {
            if (case_index > 0) try buffer.append(allocator, ',');
            try buffer.print(allocator, "{f}:", .{std.json.fmt(case.id, .{})});
            const order = plan.orderFor(judge_index, case_index) orelse return error.InvalidPlan;
            switch (order) {
                .baseline_as_a => try buffer.appendSlice(allocator, "{\"A\":\"baseline\",\"B\":\"candidate\"}"),
                .baseline_as_b => try buffer.appendSlice(allocator, "{\"A\":\"candidate\",\"B\":\"baseline\"}"),
            }
        }
        try buffer.append(allocator, '}');
    }
    try buffer.append(allocator, '}');
    return buffer.toOwnedSlice(allocator);
}

fn validateRootPair(allocator: std.mem.Allocator, first: []const u8, second: []const u8) SnapshotError!void {
    if (first.len == 0 or second.len == 0) return error.InvalidPath;
    if (try pathsOverlap(allocator, first, second)) return error.RootOverlap;
}

fn pathsOverlap(allocator: std.mem.Allocator, first: []const u8, second: []const u8) std.mem.Allocator.Error!bool {
    if (try pairwise.keyPathInsideOutput(allocator, first, second)) return true;
    return try pairwise.keyPathInsideOutput(allocator, second, first);
}

fn directoryEntryCount(
    fs: effects.FileSystem,
    allocator: std.mem.Allocator,
    path: []const u8,
) SnapshotError!?usize {
    const entries = fs.listDir(allocator, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        error.NotDir => return error.InvalidPath,
        else => return error.StorageFailure,
    };
    const count = entries.len;
    freeFsEntries(allocator, entries);
    return count;
}

fn readFileOutcome(
    fs: effects.FileSystem,
    allocator: std.mem.Allocator,
    path: []const u8,
    max_bytes: usize,
) SnapshotError!ReadOutcome {
    const read_limit = if (max_bytes == std.math.maxInt(usize)) max_bytes else max_bytes + 1;
    const data = fs.readFileAlloc(allocator, path, read_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .missing,
        error.StreamTooLong, error.FileTooBig => return .too_large,
        else => return error.StorageFailure,
    };
    if (data.len > max_bytes) {
        allocator.free(data);
        return .too_large;
    }
    return .{ .data = data };
}

fn mapFsError(err: anyerror) SnapshotError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotDir => error.InvalidPath,
        else => error.StorageFailure,
    };
}

fn freeFsEntries(allocator: std.mem.Allocator, entries: []effects.FsEntry) void {
    for (entries) |*entry| entry.deinit(allocator);
    allocator.free(entries);
}

fn lessThanFsEntry(_: void, a: effects.FsEntry, b: effects.FsEntry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn validateEntryName(name: []const u8) SnapshotError!void {
    if (!isSafeComponent(name)) return error.InvalidEntryName;
}

fn isSafeComponent(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |byte| {
        if (byte == 0 or byte == '/' or byte == '\\') return false;
    }
    return true;
}

fn isExcluded(rel_path: []const u8, name: []const u8, options: SnapshotOptions) bool {
    for (options.exclude_names) |excluded| {
        if (excluded.len > 0 and std.mem.eql(u8, excluded, name)) return true;
    }
    for (options.exclude_prefixes) |raw_prefix| {
        const prefix = std.mem.trimEnd(u8, raw_prefix, "/\\");
        if (prefix.len == 0) continue;
        if (std.mem.eql(u8, rel_path, prefix)) return true;
        if (rel_path.len > prefix.len and std.mem.startsWith(u8, rel_path, prefix)) {
            const next = rel_path[prefix.len];
            if (next == '/' or next == '\\') return true;
        }
    }
    return false;
}

fn joinPath(allocator: std.mem.Allocator, base: []const u8, rel: []const u8) std.mem.Allocator.Error![]u8 {
    if (base.len == 0) return allocator.dupe(u8, rel);
    if (rel.len == 0) return allocator.dupe(u8, base);
    const needs_sep = base[base.len - 1] != std.fs.path.sep;
    const total = base.len + rel.len + @as(usize, if (needs_sep) 1 else 0);
    const result = try allocator.alloc(u8, total);
    @memcpy(result[0..base.len], base);
    var offset = base.len;
    if (needs_sep) {
        result[offset] = std.fs.path.sep;
        offset += 1;
    }
    @memcpy(result[offset..], rel);
    return result;
}

fn joinFour(
    allocator: std.mem.Allocator,
    first: []const u8,
    second: []const u8,
    third: []const u8,
    fourth: []const u8,
) std.mem.Allocator.Error![]u8 {
    const first_two = try joinPath(allocator, first, second);
    defer allocator.free(first_two);
    const first_three = try joinPath(allocator, first_two, third);
    defer allocator.free(first_three);
    return joinPath(allocator, first_three, fourth);
}

fn testingTmpRoot(tmp: *std.testing.TmpDir) ![:0]u8 {
    const io = std.Io.Threaded.global_single_threaded.*.io();
    return tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
}

fn pathUnder(allocator: std.mem.Allocator, root: []const u8, rel: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ root, rel });
}

fn writeTestFile(fs: effects.FileSystem, root: []const u8, rel: []const u8, bytes: []const u8) !void {
    const path = try pathUnder(std.testing.allocator, root, rel);
    defer std.testing.allocator.free(path);
    try fs.writeFile(path, bytes);
}

fn deleteTestFile(fs: effects.FileSystem, root: []const u8, rel: []const u8) !void {
    const path = try pathUnder(std.testing.allocator, root, rel);
    defer std.testing.allocator.free(path);
    try fs.deleteFile(path);
}

fn readUnder(fs: effects.FileSystem, root: []const u8, rel: []const u8) ![]u8 {
    const path = try pathUnder(std.testing.allocator, root, rel);
    defer std.testing.allocator.free(path);
    return fs.readFileAlloc(std.testing.allocator, path, 1024 * 1024);
}

fn expectMissingUnder(fs: effects.FileSystem, root: []const u8, rel: []const u8) !void {
    const path = try pathUnder(std.testing.allocator, root, rel);
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.FileNotFound, fs.readFileAlloc(std.testing.allocator, path, 1024));
}

fn expectDirMissing(fs: effects.FileSystem, path: []const u8) !void {
    try std.testing.expectError(error.FileNotFound, fs.listDir(std.testing.allocator, path));
}

fn assertNoBytesInTree(
    fs: effects.FileSystem,
    allocator: std.mem.Allocator,
    root: []const u8,
    needles: []const []const u8,
) !void {
    const entries = try fs.listDir(allocator, root);
    defer {
        for (entries) |*entry| entry.deinit(allocator);
        allocator.free(entries);
    }
    for (entries) |entry| {
        const path = try pathUnder(allocator, root, entry.name);
        defer allocator.free(path);
        switch (entry.kind) {
            .directory => try assertNoBytesInTree(fs, allocator, path, needles),
            .file => {
                const data = try fs.readFileAlloc(allocator, path, 1024 * 1024);
                defer allocator.free(data);
                for (needles) |needle| {
                    if (std.mem.indexOf(u8, data, needle) != null) return error.TestUnexpectedResult;
                }
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "file tree snapshot syncs files, exclusions and stale entries" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const source = try pathUnder(std.testing.allocator, root, "source");
    defer std.testing.allocator.free(source);
    const snapshot_root = try pathUnder(std.testing.allocator, root, "snapshot");
    defer std.testing.allocator.free(snapshot_root);

    try writeTestFile(fs, source, "a.txt", "alpha");
    try writeTestFile(fs, source, "dir/b.txt", "beta");
    try writeTestFile(fs, source, "old.txt", "old");
    try writeTestFile(fs, source, "transcript.md", "secret");
    try writeTestFile(fs, source, "dir/ignore/skip.txt", "skip");
    const empty_dir = try pathUnder(std.testing.allocator, source, "empty");
    defer std.testing.allocator.free(empty_dir);
    try fs.makePath(empty_dir);

    const options = SnapshotOptions{
        .exclude_names = &.{"transcript.md"},
        .exclude_prefixes = &.{"dir/ignore"},
    };
    var snapshot = FileTreeSnapshot.init(fs);
    const first = try snapshot.capture(std.testing.allocator, source, snapshot_root, options);
    try std.testing.expectEqual(@as(usize, 3), first.files);
    try std.testing.expectEqual(@as(usize, 2), first.directories);
    try std.testing.expectEqual(@as(usize, 12), first.bytes);
    try std.testing.expectEqual(@as(usize, 3), first.files_written);
    try std.testing.expectEqual(@as(usize, 0), first.files_unchanged);
    try std.testing.expectEqual(@as(usize, 0), first.files_removed);
    try std.testing.expectEqual(@as(usize, 2), first.directories_created);
    try std.testing.expectEqual(@as(usize, 12), first.bytes_written);

    const a_snapshot = try readUnder(fs, snapshot_root, "a.txt");
    defer std.testing.allocator.free(a_snapshot);
    try std.testing.expectEqualStrings("alpha", a_snapshot);
    try expectMissingUnder(fs, snapshot_root, "transcript.md");
    try expectMissingUnder(fs, snapshot_root, "dir/ignore/skip.txt");

    try writeTestFile(fs, source, "a.txt", "alpha2");
    try deleteTestFile(fs, source, "old.txt");
    try writeTestFile(fs, source, "c.txt", "gamma");
    const second = try snapshot.capture(std.testing.allocator, source, snapshot_root, options);
    try std.testing.expectEqual(@as(usize, 3), second.files);
    try std.testing.expectEqual(@as(usize, 2), second.directories);
    try std.testing.expectEqual(@as(usize, 15), second.bytes);
    try std.testing.expectEqual(@as(usize, 2), second.files_written);
    try std.testing.expectEqual(@as(usize, 1), second.files_unchanged);
    try std.testing.expectEqual(@as(usize, 1), second.files_removed);
    try std.testing.expectEqual(@as(usize, 0), second.directories_created);
    try std.testing.expectEqual(@as(usize, 11), second.bytes_written);

    const a_updated = try readUnder(fs, snapshot_root, "a.txt");
    defer std.testing.allocator.free(a_updated);
    try std.testing.expectEqualStrings("alpha2", a_updated);
    const c_snapshot = try readUnder(fs, snapshot_root, "c.txt");
    defer std.testing.allocator.free(c_snapshot);
    try std.testing.expectEqualStrings("gamma", c_snapshot);
    try expectMissingUnder(fs, snapshot_root, "old.txt");
}

test "file tree restore recreates files, preserves exclusions and removes stale entries" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const source = try pathUnder(std.testing.allocator, root, "source");
    defer std.testing.allocator.free(source);
    const snapshot_root = try pathUnder(std.testing.allocator, root, "snapshot");
    defer std.testing.allocator.free(snapshot_root);
    const target = try pathUnder(std.testing.allocator, root, "target");
    defer std.testing.allocator.free(target);

    try writeTestFile(fs, source, "a.txt", "alpha");
    try writeTestFile(fs, source, "dir/b.txt", "beta");
    const empty_dir = try pathUnder(std.testing.allocator, source, "empty");
    defer std.testing.allocator.free(empty_dir);
    try fs.makePath(empty_dir);

    const options = SnapshotOptions{ .exclude_names = &.{"transcript.md"} };
    var snapshot = FileTreeSnapshot.init(fs);
    _ = try snapshot.capture(std.testing.allocator, source, snapshot_root, options);

    try writeTestFile(fs, target, "a.txt", "wrong");
    try writeTestFile(fs, target, "dir/b.txt", "beta");
    try writeTestFile(fs, target, "stale.txt", "stale");
    try writeTestFile(fs, target, "extra/file.txt", "extra");
    try writeTestFile(fs, target, "transcript.md", "keep");
    try writeTestFile(fs, target, "keep/transcript.md", "keep2");

    const first = try snapshot.restore(std.testing.allocator, snapshot_root, target, options);
    try std.testing.expectEqual(@as(usize, 2), first.files);
    try std.testing.expectEqual(@as(usize, 2), first.directories);
    try std.testing.expectEqual(@as(usize, 9), first.bytes);
    try std.testing.expectEqual(@as(usize, 1), first.files_written);
    try std.testing.expectEqual(@as(usize, 1), first.files_unchanged);
    try std.testing.expectEqual(@as(usize, 2), first.files_removed);
    try std.testing.expectEqual(@as(usize, 1), first.directories_created);
    try std.testing.expectEqual(@as(usize, 5), first.bytes_written);

    const restored_a = try readUnder(fs, target, "a.txt");
    defer std.testing.allocator.free(restored_a);
    try std.testing.expectEqualStrings("alpha", restored_a);
    const restored_b = try readUnder(fs, target, "dir/b.txt");
    defer std.testing.allocator.free(restored_b);
    try std.testing.expectEqualStrings("beta", restored_b);
    try expectMissingUnder(fs, target, "stale.txt");
    try expectMissingUnder(fs, target, "extra/file.txt");
    const kept_transcript = try readUnder(fs, target, "transcript.md");
    defer std.testing.allocator.free(kept_transcript);
    try std.testing.expectEqualStrings("keep", kept_transcript);
    const kept_nested = try readUnder(fs, target, "keep/transcript.md");
    defer std.testing.allocator.free(kept_nested);
    try std.testing.expectEqualStrings("keep2", kept_nested);

    const second = try snapshot.restore(std.testing.allocator, snapshot_root, target, options);
    try std.testing.expectEqual(@as(usize, 0), second.files_written);
    try std.testing.expectEqual(@as(usize, 2), second.files_unchanged);
    try std.testing.expectEqual(@as(usize, 0), second.files_removed);
    try std.testing.expectEqual(@as(usize, 0), second.directories_created);
    try std.testing.expectEqual(@as(usize, 0), second.bytes_written);

    try writeTestFile(fs, target, "a.txt", "broken");
    const third = try snapshot.restore(std.testing.allocator, snapshot_root, target, options);
    try std.testing.expectEqual(@as(usize, 1), third.files_written);
    try std.testing.expectEqual(@as(usize, 1), third.files_unchanged);
    try std.testing.expectEqual(@as(usize, 5), third.bytes_written);
    const repaired = try readUnder(fs, target, "a.txt");
    defer std.testing.allocator.free(repaired);
    try std.testing.expectEqualStrings("alpha", repaired);
}

test "file tree restore detects path conflicts before mutating the target" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const source = try pathUnder(std.testing.allocator, root, "source");
    defer std.testing.allocator.free(source);
    const snapshot_root = try pathUnder(std.testing.allocator, root, "snapshot");
    defer std.testing.allocator.free(snapshot_root);
    const target = try pathUnder(std.testing.allocator, root, "target");
    defer std.testing.allocator.free(target);

    try writeTestFile(fs, source, "a", "file-a");
    try writeTestFile(fs, source, "b/x.txt", "snap-b");
    var snapshot = FileTreeSnapshot.init(fs);
    _ = try snapshot.capture(std.testing.allocator, source, snapshot_root, .{});

    try writeTestFile(fs, target, "a/keep.txt", "keep");
    try writeTestFile(fs, target, "b", "target-b-file");
    try writeTestFile(fs, target, "stale.txt", "stale");

    try std.testing.expectError(error.PathConflict, snapshot.restore(std.testing.allocator, snapshot_root, target, .{}));

    const keep = try readUnder(fs, target, "a/keep.txt");
    defer std.testing.allocator.free(keep);
    try std.testing.expectEqualStrings("keep", keep);
    const target_b = try readUnder(fs, target, "b");
    defer std.testing.allocator.free(target_b);
    try std.testing.expectEqualStrings("target-b-file", target_b);
    const stale = try readUnder(fs, target, "stale.txt");
    defer std.testing.allocator.free(stale);
    try std.testing.expectEqualStrings("stale", stale);
}

test "file tree snapshot rejects overlapping roots and missing directories" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const source = try pathUnder(std.testing.allocator, root, "src");
    defer std.testing.allocator.free(source);
    const snapshot_root = try pathUnder(std.testing.allocator, root, "snap");
    defer std.testing.allocator.free(snapshot_root);
    const nested = try pathUnder(std.testing.allocator, source, "nested");
    defer std.testing.allocator.free(nested);
    const missing = try pathUnder(std.testing.allocator, root, "missing");
    defer std.testing.allocator.free(missing);

    try fs.makePath(source);
    try fs.makePath(snapshot_root);
    var snapshot = FileTreeSnapshot.init(fs);

    try std.testing.expectError(error.InvalidPath, snapshot.capture(std.testing.allocator, "", snapshot_root, .{}));
    try std.testing.expectError(error.InvalidPath, snapshot.restore(std.testing.allocator, snapshot_root, "", .{}));
    try std.testing.expectError(error.RootOverlap, snapshot.capture(std.testing.allocator, source, source, .{}));
    try std.testing.expectError(error.RootOverlap, snapshot.capture(std.testing.allocator, source, nested, .{}));
    try std.testing.expectError(error.RootOverlap, snapshot.restore(std.testing.allocator, source, nested, .{}));
    try std.testing.expectError(error.SourceMissing, snapshot.capture(std.testing.allocator, missing, snapshot_root, .{}));
    try std.testing.expectError(error.SnapshotMissing, snapshot.restore(std.testing.allocator, missing, snapshot_root, .{}));
}

test "file tree snapshot enforces entry, depth, size limits and preflight conflicts" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    var snapshot = FileTreeSnapshot.init(fs);

    const entries_source = try pathUnder(std.testing.allocator, root, "entries_source");
    defer std.testing.allocator.free(entries_source);
    const entries_snapshot = try pathUnder(std.testing.allocator, root, "entries_snapshot");
    defer std.testing.allocator.free(entries_snapshot);
    try writeTestFile(fs, entries_source, "a.txt", "a");
    try writeTestFile(fs, entries_source, "b.txt", "b");
    try std.testing.expectError(error.TooManyEntries, snapshot.capture(std.testing.allocator, entries_source, entries_snapshot, .{ .max_entries = 1 }));
    try expectDirMissing(fs, entries_snapshot);

    const depth_source = try pathUnder(std.testing.allocator, root, "depth_source");
    defer std.testing.allocator.free(depth_source);
    const depth_snapshot = try pathUnder(std.testing.allocator, root, "depth_snapshot");
    defer std.testing.allocator.free(depth_snapshot);
    try writeTestFile(fs, depth_source, "a/b/c.txt", "deep");
    try std.testing.expectError(error.DepthLimitExceeded, snapshot.capture(std.testing.allocator, depth_source, depth_snapshot, .{ .max_depth = 2 }));
    try expectDirMissing(fs, depth_snapshot);

    const size_source = try pathUnder(std.testing.allocator, root, "size_source");
    defer std.testing.allocator.free(size_source);
    const size_snapshot = try pathUnder(std.testing.allocator, root, "size_snapshot");
    defer std.testing.allocator.free(size_snapshot);
    try writeTestFile(fs, size_source, "big.txt", "abcd");
    try std.testing.expectError(error.FileTooLarge, snapshot.capture(std.testing.allocator, size_source, size_snapshot, .{ .max_file_bytes = 3 }));
    try expectDirMissing(fs, size_snapshot);
    const exact = try snapshot.capture(std.testing.allocator, size_source, size_snapshot, .{ .max_file_bytes = 4 });
    try std.testing.expectEqual(@as(usize, 4), exact.bytes);
    try std.testing.expectEqual(@as(usize, 1), exact.files_written);

    const total_source = try pathUnder(std.testing.allocator, root, "total_source");
    defer std.testing.allocator.free(total_source);
    const total_snapshot = try pathUnder(std.testing.allocator, root, "total_snapshot");
    defer std.testing.allocator.free(total_snapshot);
    try writeTestFile(fs, total_source, "a.txt", "abc");
    try writeTestFile(fs, total_source, "b.txt", "def");
    try std.testing.expectError(error.TotalBytesExceeded, snapshot.capture(std.testing.allocator, total_source, total_snapshot, .{ .max_total_bytes = 5 }));
    try expectDirMissing(fs, total_snapshot);
    const total_ok = try snapshot.capture(std.testing.allocator, total_source, total_snapshot, .{ .max_total_bytes = 6 });
    try std.testing.expectEqual(@as(usize, 2), total_ok.files);
    try std.testing.expectEqual(@as(usize, 6), total_ok.bytes);

    const conflict_source = try pathUnder(std.testing.allocator, root, "conflict_source");
    defer std.testing.allocator.free(conflict_source);
    const conflict_snapshot = try pathUnder(std.testing.allocator, root, "conflict_snapshot");
    defer std.testing.allocator.free(conflict_snapshot);
    try writeTestFile(fs, conflict_source, "x", "file-x");
    try writeTestFile(fs, conflict_snapshot, "x/old.txt", "old");
    try std.testing.expectError(error.PathConflict, snapshot.capture(std.testing.allocator, conflict_source, conflict_snapshot, .{}));
    const old = try readUnder(fs, conflict_snapshot, "x/old.txt");
    defer std.testing.allocator.free(old);
    try std.testing.expectEqualStrings("old", old);
}

test "blind material adapter writes A/B copies, key JSON and redacted content" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const baseline = try pathUnder(std.testing.allocator, root, "baseline");
    defer std.testing.allocator.free(baseline);
    const candidate = try pathUnder(std.testing.allocator, root, "candidate");
    defer std.testing.allocator.free(candidate);
    const output = try pathUnder(std.testing.allocator, root, "blind");
    defer std.testing.allocator.free(output);
    const key_path = try pathUnder(std.testing.allocator, root, "keys/key.json");
    defer std.testing.allocator.free(key_path);
    const custom = "/custom/secret";

    const baseline_main = try std.fmt.allocPrint(std.testing.allocator, "baseline root={s} custom={s}", .{ baseline, custom });
    defer std.testing.allocator.free(baseline_main);
    const candidate_main = try std.fmt.allocPrint(std.testing.allocator, "candidate root={s} custom={s}", .{ candidate, custom });
    defer std.testing.allocator.free(candidate_main);

    try writeTestFile(fs, baseline, "case-1/main.md", baseline_main);
    try writeTestFile(fs, baseline, "case-1/nested/info.txt", "nested baseline");
    try writeTestFile(fs, baseline, "case-1/transcript.md", "baseline transcript");
    try writeTestFile(fs, baseline, "case-1/.git/config", "baseline git");
    try writeTestFile(fs, baseline, "case-1/private/skip.txt", "baseline private");
    try writeTestFile(fs, candidate, "case-1/main.md", candidate_main);
    try writeTestFile(fs, candidate, "case-1/nested/info.txt", "nested candidate");
    try writeTestFile(fs, candidate, "case-1/__pycache__/cache.pyc", "candidate cache");
    try writeTestFile(fs, candidate, "case-1/private/skip.txt", "candidate private");
    try writeTestFile(fs, baseline, "case-2/readme.txt", "second baseline");
    try writeTestFile(fs, candidate, "case-2/readme.txt", "second candidate");

    const cases = [_]pairwise.EvalCase{
        .{ .id = "case-1" },
        .{ .id = "case-2" },
    };
    var plan = try pairwise.PairingPlan.init(std.testing.allocator, &cases, 2, 0x51a7_2027);
    defer plan.deinit(std.testing.allocator);
    try std.testing.expect(plan.orderFor(0, 0).? != plan.orderFor(1, 0).?);

    var adapter = BlindMaterialAdapter.init(fs);
    const report = try adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
        .exclude_prefixes = &.{"private"},
        .redact_paths = &.{custom},
    });
    try std.testing.expectEqual(@as(usize, 2), report.judges);
    try std.testing.expectEqual(@as(usize, 2), report.cases);
    try std.testing.expectEqual(@as(usize, 12), report.files_copied);
    try std.testing.expectEqual(@as(usize, 4), report.redacted_files);
    try std.testing.expect(report.bytes_written > 0);

    for (0..2) |judge_index| {
        var judge_buffer: [32]u8 = undefined;
        const judge_name = std.fmt.bufPrint(&judge_buffer, "j{d}", .{judge_index + 1}) catch unreachable;
        for (cases, 0..) |case, case_index| {
            const order = plan.orderFor(judge_index, case_index).?;
            const case_prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ judge_name, case.id });
            defer std.testing.allocator.free(case_prefix);
            const a_prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/A", .{case_prefix});
            defer std.testing.allocator.free(a_prefix);
            const b_prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/B", .{case_prefix});
            defer std.testing.allocator.free(b_prefix);

            if (case_index == 0) {
                const main_a = try std.fmt.allocPrint(std.testing.allocator, "{s}/main.md", .{a_prefix});
                defer std.testing.allocator.free(main_a);
                const main_b = try std.fmt.allocPrint(std.testing.allocator, "{s}/main.md", .{b_prefix});
                defer std.testing.allocator.free(main_b);
                const a_bytes = try readUnder(fs, output, main_a);
                defer std.testing.allocator.free(a_bytes);
                const b_bytes = try readUnder(fs, output, main_b);
                defer std.testing.allocator.free(b_bytes);
                const expected_a = if (order == .baseline_as_a) "baseline root=<dir> custom=<dir>" else "candidate root=<dir> custom=<dir>";
                const expected_b = if (order == .baseline_as_a) "candidate root=<dir> custom=<dir>" else "baseline root=<dir> custom=<dir>";
                try std.testing.expectEqualStrings(expected_a, a_bytes);
                try std.testing.expectEqualStrings(expected_b, b_bytes);

                const nested_a = try std.fmt.allocPrint(std.testing.allocator, "{s}/nested/info.txt", .{a_prefix});
                defer std.testing.allocator.free(nested_a);
                const nested_bytes = try readUnder(fs, output, nested_a);
                defer std.testing.allocator.free(nested_bytes);
                const nested_expected = if (order == .baseline_as_a) "nested baseline" else "nested candidate";
                try std.testing.expectEqualStrings(nested_expected, nested_bytes);

                const excluded_transcript = try std.fmt.allocPrint(std.testing.allocator, "{s}/transcript.md", .{a_prefix});
                defer std.testing.allocator.free(excluded_transcript);
                try expectMissingUnder(fs, output, excluded_transcript);
                const excluded_git = try std.fmt.allocPrint(std.testing.allocator, "{s}/.git/config", .{a_prefix});
                defer std.testing.allocator.free(excluded_git);
                try expectMissingUnder(fs, output, excluded_git);
                const excluded_cache = try std.fmt.allocPrint(std.testing.allocator, "{s}/__pycache__/cache.pyc", .{a_prefix});
                defer std.testing.allocator.free(excluded_cache);
                try expectMissingUnder(fs, output, excluded_cache);
                const excluded_private_a = try std.fmt.allocPrint(std.testing.allocator, "{s}/private/skip.txt", .{a_prefix});
                defer std.testing.allocator.free(excluded_private_a);
                try expectMissingUnder(fs, output, excluded_private_a);
                const excluded_private_b = try std.fmt.allocPrint(std.testing.allocator, "{s}/private/skip.txt", .{b_prefix});
                defer std.testing.allocator.free(excluded_private_b);
                try expectMissingUnder(fs, output, excluded_private_b);
            } else {
                const readme_a = try std.fmt.allocPrint(std.testing.allocator, "{s}/readme.txt", .{a_prefix});
                defer std.testing.allocator.free(readme_a);
                const readme_b = try std.fmt.allocPrint(std.testing.allocator, "{s}/readme.txt", .{b_prefix});
                defer std.testing.allocator.free(readme_b);
                const a_bytes = try readUnder(fs, output, readme_a);
                defer std.testing.allocator.free(a_bytes);
                const b_bytes = try readUnder(fs, output, readme_b);
                defer std.testing.allocator.free(b_bytes);
                const expected_a = if (order == .baseline_as_a) "second baseline" else "second candidate";
                const expected_b = if (order == .baseline_as_a) "second candidate" else "second baseline";
                try std.testing.expectEqualStrings(expected_a, a_bytes);
                try std.testing.expectEqualStrings(expected_b, b_bytes);
            }
        }
    }

    const key_bytes = try readUnder(fs, root, "keys/key.json");
    defer std.testing.allocator.free(key_bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, key_bytes, .{});
    defer parsed.deinit();
    const root_object = parsed.value.object;
    for (0..2) |judge_index| {
        var judge_buffer: [32]u8 = undefined;
        const judge_name = std.fmt.bufPrint(&judge_buffer, "j{d}", .{judge_index + 1}) catch unreachable;
        const judge_object = root_object.get(judge_name).?.object;
        for (cases, 0..) |case, case_index| {
            const mapping = judge_object.get(case.id).?.object;
            const order = plan.orderFor(judge_index, case_index).?;
            const expected_a = if (order == .baseline_as_a) "baseline" else "candidate";
            const expected_b = if (order == .baseline_as_a) "candidate" else "baseline";
            try std.testing.expectEqualStrings(expected_a, mapping.get("A").?.string);
            try std.testing.expectEqualStrings(expected_b, mapping.get("B").?.string);
        }
    }
    try assertNoBytesInTree(fs, std.testing.allocator, output, &.{ baseline, candidate, custom });
}

test "blind material adapter rejects unsafe roots, keys, plans and case ids" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const baseline = try pathUnder(std.testing.allocator, root, "baseline");
    defer std.testing.allocator.free(baseline);
    const candidate = try pathUnder(std.testing.allocator, root, "candidate");
    defer std.testing.allocator.free(candidate);
    const output = try pathUnder(std.testing.allocator, root, "blind");
    defer std.testing.allocator.free(output);
    const key_path = try pathUnder(std.testing.allocator, root, "keys/key.json");
    defer std.testing.allocator.free(key_path);
    try writeTestFile(fs, baseline, "case-1/file.txt", "b");
    try writeTestFile(fs, candidate, "case-1/file.txt", "c");

    const cases = [_]pairwise.EvalCase{.{ .id = "case-1" }};
    var plan = try pairwise.PairingPlan.init(std.testing.allocator, &cases, 1, 7);
    defer plan.deinit(std.testing.allocator);
    var adapter = BlindMaterialAdapter.init(fs);

    const key_inside = try pathUnder(std.testing.allocator, output, "key.json");
    defer std.testing.allocator.free(key_inside);
    try std.testing.expectError(error.KeyInsideOutput, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_inside,
    }));
    try expectDirMissing(fs, output);

    const key_in_baseline = try pathUnder(std.testing.allocator, baseline, "key.json");
    defer std.testing.allocator.free(key_in_baseline);
    try std.testing.expectError(error.KeyConflict, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_in_baseline,
    }));
    try expectDirMissing(fs, output);

    const output_in_baseline = try pathUnder(std.testing.allocator, baseline, "blind");
    defer std.testing.allocator.free(output_in_baseline);
    try std.testing.expectError(error.RootOverlap, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output_in_baseline,
        .key_path = key_path,
    }));

    try std.testing.expectError(error.RootOverlap, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = baseline,
        .output_root = output,
        .key_path = key_path,
    }));

    const bad_cases = [_]pairwise.EvalCase{.{ .id = "../escape" }};
    var bad_plan = try pairwise.PairingPlan.init(std.testing.allocator, &bad_cases, 1, 7);
    defer bad_plan.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidCaseId, adapter.generate(std.testing.allocator, .{
        .cases = &bad_cases,
        .plan = &bad_plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    }));
    try expectDirMissing(fs, output);

    const two_cases = [_]pairwise.EvalCase{
        .{ .id = "case-1" },
        .{ .id = "case-2" },
    };
    try std.testing.expectError(error.InvalidPlan, adapter.generate(std.testing.allocator, .{
        .cases = &two_cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    }));

    const duplicate_cases = [_]pairwise.EvalCase{
        .{ .id = "case-1" },
        .{ .id = "case-1" },
    };
    var duplicate_orders = [_]pairwise.LabelOrder{ .baseline_as_a, .baseline_as_a };
    var duplicate_plan = pairwise.PairingPlan{
        .judge_count = 1,
        .case_count = 2,
        .orders = &duplicate_orders,
    };
    try std.testing.expectError(error.DuplicateCaseId, adapter.generate(std.testing.allocator, .{
        .cases = &duplicate_cases,
        .plan = &duplicate_plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    }));
    try expectDirMissing(fs, output);
}

test "blind material adapter guards existing output and overwrites files safely" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const baseline = try pathUnder(std.testing.allocator, root, "baseline");
    defer std.testing.allocator.free(baseline);
    const candidate = try pathUnder(std.testing.allocator, root, "candidate");
    defer std.testing.allocator.free(candidate);
    const output = try pathUnder(std.testing.allocator, root, "blind");
    defer std.testing.allocator.free(output);
    const key_path = try pathUnder(std.testing.allocator, root, "keys/key.json");
    defer std.testing.allocator.free(key_path);

    try writeTestFile(fs, baseline, "case-1/file.txt", "base1");
    try writeTestFile(fs, candidate, "case-1/file.txt", "cand1");
    const cases = [_]pairwise.EvalCase{.{ .id = "case-1" }};
    var plan = try pairwise.PairingPlan.init(std.testing.allocator, &cases, 1, 9);
    defer plan.deinit(std.testing.allocator);
    var adapter = BlindMaterialAdapter.init(fs);

    const first = try adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    });
    try std.testing.expectEqual(@as(usize, 2), first.files_copied);

    try writeTestFile(fs, output, "stale.txt", "stale");
    try writeTestFile(fs, output, "j1/case-1/A/stale.txt", "stale-a");
    try std.testing.expectError(error.OutputExists, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    }));
    const stale_kept = try readUnder(fs, output, "stale.txt");
    defer std.testing.allocator.free(stale_kept);
    try std.testing.expectEqualStrings("stale", stale_kept);

    try writeTestFile(fs, baseline, "case-1/file.txt", "base2");
    try writeTestFile(fs, candidate, "case-1/file.txt", "cand2");
    const second = try adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
        .overwrite = true,
    });
    try std.testing.expectEqual(@as(usize, 2), second.files_copied);
    try expectMissingUnder(fs, output, "stale.txt");
    try expectMissingUnder(fs, output, "j1/case-1/A/stale.txt");
    const order = plan.orderFor(0, 0).?;
    const a_content = try readUnder(fs, output, "j1/case-1/A/file.txt");
    defer std.testing.allocator.free(a_content);
    const b_content = try readUnder(fs, output, "j1/case-1/B/file.txt");
    defer std.testing.allocator.free(b_content);
    const expected_a = if (order == .baseline_as_a) "base2" else "cand2";
    const expected_b = if (order == .baseline_as_a) "cand2" else "base2";
    try std.testing.expectEqualStrings(expected_a, a_content);
    try std.testing.expectEqualStrings(expected_b, b_content);

    const conflict_output = try pathUnder(std.testing.allocator, root, "conflict");
    defer std.testing.allocator.free(conflict_output);
    const conflict_key = try pathUnder(std.testing.allocator, root, "keys/conflict-key.json");
    defer std.testing.allocator.free(conflict_key);
    const blocking_dir = try pathUnder(std.testing.allocator, conflict_output, "j1/case-1/A/file.txt");
    defer std.testing.allocator.free(blocking_dir);
    try fs.makePath(blocking_dir);
    try writeTestFile(fs, conflict_output, "marker.txt", "keep");
    try std.testing.expectError(error.PathConflict, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = conflict_output,
        .key_path = conflict_key,
        .overwrite = true,
    }));
    const marker = try readUnder(fs, conflict_output, "marker.txt");
    defer std.testing.allocator.free(marker);
    try std.testing.expectEqualStrings("keep", marker);
}

test "blind material adapter rejects missing and empty case outputs before writing" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try testingTmpRoot(&tmp_dir);
    defer std.testing.allocator.free(root);

    var native = effects.NativeFileSystem.init();
    const fs = native.fileSystem();
    const baseline = try pathUnder(std.testing.allocator, root, "baseline");
    defer std.testing.allocator.free(baseline);
    const candidate = try pathUnder(std.testing.allocator, root, "candidate");
    defer std.testing.allocator.free(candidate);
    const output = try pathUnder(std.testing.allocator, root, "blind");
    defer std.testing.allocator.free(output);
    const key_path = try pathUnder(std.testing.allocator, root, "keys/key.json");
    defer std.testing.allocator.free(key_path);

    try writeTestFile(fs, baseline, "case-1/file.txt", "b1");
    try writeTestFile(fs, candidate, "case-1/file.txt", "c1");
    try writeTestFile(fs, baseline, "case-2/file.txt", "b2");
    const cases = [_]pairwise.EvalCase{
        .{ .id = "case-1" },
        .{ .id = "case-2" },
    };
    var plan = try pairwise.PairingPlan.init(std.testing.allocator, &cases, 1, 11);
    defer plan.deinit(std.testing.allocator);
    var adapter = BlindMaterialAdapter.init(fs);

    try std.testing.expectError(error.MissingCaseOutput, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    }));
    try expectDirMissing(fs, output);

    const candidate_case_two = try pathUnder(std.testing.allocator, candidate, "case-2");
    defer std.testing.allocator.free(candidate_case_two);
    try fs.makePath(candidate_case_two);
    try std.testing.expectError(error.EmptyCaseOutput, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    }));
    try expectDirMissing(fs, output);

    try writeTestFile(fs, candidate, "case-2/transcript.md", "excluded");
    try std.testing.expectError(error.EmptyCaseOutput, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = output,
        .key_path = key_path,
    }));
    try expectDirMissing(fs, output);

    const existing_output = try pathUnder(std.testing.allocator, root, "existing");
    defer std.testing.allocator.free(existing_output);
    const existing_key = try pathUnder(std.testing.allocator, root, "keys/existing-key.json");
    defer std.testing.allocator.free(existing_key);
    try writeTestFile(fs, existing_output, "marker.txt", "keep");
    try std.testing.expectError(error.EmptyCaseOutput, adapter.generate(std.testing.allocator, .{
        .cases = &cases,
        .plan = &plan,
        .baseline_root = baseline,
        .candidate_root = candidate,
        .output_root = existing_output,
        .key_path = existing_key,
        .overwrite = true,
    }));
    const marker = try readUnder(fs, existing_output, "marker.txt");
    defer std.testing.allocator.free(marker);
    try std.testing.expectEqualStrings("keep", marker);
    try expectMissingUnder(fs, root, "keys/existing-key.json");
}

test "blind material redactor replaces raw, escaped and percent-encoded paths longest-first" {
    var empty_plan = pairwise.PairingPlan{};
    const root_path = "/tmp/base\"dir";
    const child_path = "/tmp/base\"dir/child";
    const options = BlindMaterialOptions{
        .cases = &.{},
        .plan = &empty_plan,
        .baseline_root = root_path,
        .candidate_root = "/tmp/candidate",
        .output_root = "/tmp/output",
        .key_path = "/tmp/key.json",
        .redact_paths = &.{child_path},
    };
    var redactor = try Redactor.init(std.testing.allocator, options);
    defer redactor.deinit(std.testing.allocator);

    const raw_child_input = "see " ++ child_path ++ " end";
    const raw_child = try redactor.apply(std.testing.allocator, raw_child_input, "<dir>");
    defer std.testing.allocator.free(raw_child.bytes);
    try std.testing.expect(raw_child.redacted);
    try std.testing.expectEqualStrings("see <dir> end", raw_child.bytes);

    const raw_root_input = "root " ++ root_path ++ " end";
    const raw_root = try redactor.apply(std.testing.allocator, raw_root_input, "<dir>");
    defer std.testing.allocator.free(raw_root.bytes);
    try std.testing.expect(raw_root.redacted);
    try std.testing.expectEqualStrings("root <dir> end", raw_root.bytes);

    const escaped_input = "json /tmp/base\\\"dir end";
    const escaped = try redactor.apply(std.testing.allocator, escaped_input, "<dir>");
    defer std.testing.allocator.free(escaped.bytes);
    try std.testing.expect(escaped.redacted);
    try std.testing.expectEqualStrings("json <dir> end", escaped.bytes);

    const encoded_input = "url %2Ftmp%2Fbase%22dir end";
    const encoded = try redactor.apply(std.testing.allocator, encoded_input, "<dir>");
    defer std.testing.allocator.free(encoded.bytes);
    try std.testing.expect(encoded.redacted);
    try std.testing.expectEqualStrings("url <dir> end", encoded.bytes);

    const lower_encoded_input = "url %2ftmp%2fbase%22dir end";
    const lower_encoded = try redactor.apply(std.testing.allocator, lower_encoded_input, "<dir>");
    defer std.testing.allocator.free(lower_encoded.bytes);
    try std.testing.expect(lower_encoded.redacted);
    try std.testing.expectEqualStrings("url <dir> end", lower_encoded.bytes);

    const plain_input = "nothing to hide";
    const plain = try redactor.apply(std.testing.allocator, plain_input, "<dir>");
    defer std.testing.allocator.free(plain.bytes);
    try std.testing.expect(!plain.redacted);
    try std.testing.expectEqualStrings(plain_input, plain.bytes);
}

const FakeFsEntryConfig = struct {
    name: []const u8,
    kind: effects.FsEntryKind,
};

const FakeFileSystem = struct {
    list_path: []const u8,
    entries: []const FakeFsEntryConfig,
    read_path: ?[]const u8 = null,
    read_bytes: []const u8 = "",
    fail_atomic_write: bool = false,
    fail_delete: bool = false,
    atomic_write_calls: usize = 0,
    delete_calls: usize = 0,
    make_path_calls: usize = 0,

    const vtable = effects.FileSystem.VTable{
        .read_file_alloc = readFileAllocErased,
        .write_file = writeFileErased,
        .atomic_write_file = atomicWriteFileErased,
        .list_dir = listDirErased,
        .delete_file = deleteFileErased,
        .move_file = moveFileErased,
        .make_path = makePathErased,
        .name = nameErased,
        .deinit = null,
    };

    fn fileSystem(self: *FakeFileSystem) effects.FileSystem {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn readFileAllocErased(ptr: *anyopaque, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) anyerror![]u8 {
        const self: *FakeFileSystem = @ptrCast(@alignCast(ptr));
        const expected = self.read_path orelse return error.FileNotFound;
        if (!std.mem.eql(u8, path, expected)) return error.FileNotFound;
        if (self.read_bytes.len > max_bytes) return error.StreamTooLong;
        return allocator.dupe(u8, self.read_bytes);
    }

    pub fn writeFileErased(_: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        return error.Unsupported;
    }

    pub fn atomicWriteFileErased(ptr: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        const self: *FakeFileSystem = @ptrCast(@alignCast(ptr));
        self.atomic_write_calls += 1;
        if (self.fail_atomic_write) return error.AccessDenied;
    }

    pub fn listDirErased(ptr: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]effects.FsEntry {
        const self: *FakeFileSystem = @ptrCast(@alignCast(ptr));
        if (!std.mem.eql(u8, path, self.list_path)) return error.FileNotFound;
        const result = try allocator.alloc(effects.FsEntry, self.entries.len);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |*entry| entry.deinit(allocator);
            allocator.free(result);
        }
        for (self.entries, 0..) |config, index| {
            result[index] = .{ .name = try allocator.dupe(u8, config.name), .kind = config.kind };
            built += 1;
        }
        return result;
    }

    pub fn deleteFileErased(ptr: *anyopaque, _: []const u8) anyerror!void {
        const self: *FakeFileSystem = @ptrCast(@alignCast(ptr));
        self.delete_calls += 1;
        if (self.fail_delete) return error.AccessDenied;
    }

    pub fn moveFileErased(_: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        return error.Unsupported;
    }

    pub fn makePathErased(ptr: *anyopaque, _: []const u8) anyerror!void {
        const self: *FakeFileSystem = @ptrCast(@alignCast(ptr));
        self.make_path_calls += 1;
    }

    pub fn nameErased(_: *anyopaque) []const u8 {
        return "fake";
    }
};

test "fake filesystem rejects unsafe names and unsupported kinds and maps failures" {
    const invalid_names = [_][]const u8{ "", ".", "..", "a/b", "a\\b", "a\x00b" };
    for (invalid_names) |invalid_name| {
        const entries = [_]FakeFsEntryConfig{.{ .name = invalid_name, .kind = .file }};
        var fake = FakeFileSystem{ .list_path = "/src", .entries = &entries };
        var snapshot = FileTreeSnapshot.init(fake.fileSystem());
        try std.testing.expectError(error.InvalidEntryName, snapshot.capture(std.testing.allocator, "/src", "/snap", .{}));
        try std.testing.expectEqual(@as(usize, 0), fake.atomic_write_calls);
        try std.testing.expectEqual(@as(usize, 0), fake.delete_calls);
    }

    const link_entries = [_]FakeFsEntryConfig{.{ .name = "link", .kind = .sym_link }};
    var link_fake = FakeFileSystem{ .list_path = "/src", .entries = &link_entries };
    var link_snapshot = FileTreeSnapshot.init(link_fake.fileSystem());
    try std.testing.expectError(error.UnsupportedEntry, link_snapshot.capture(std.testing.allocator, "/src", "/snap", .{}));
    try std.testing.expectEqual(@as(usize, 0), link_fake.atomic_write_calls);

    const excluded_entries = [_]FakeFsEntryConfig{.{ .name = ".git", .kind = .sym_link }};
    var excluded_fake = FakeFileSystem{ .list_path = "/src", .entries = &excluded_entries };
    var excluded_snapshot = FileTreeSnapshot.init(excluded_fake.fileSystem());
    const skipped = try excluded_snapshot.capture(std.testing.allocator, "/src", "/snap", .{ .exclude_names = &.{".git"} });
    try std.testing.expectEqual(@as(usize, 0), skipped.files);
    try std.testing.expectEqual(@as(usize, 1), excluded_fake.make_path_calls);

    const file_entries = [_]FakeFsEntryConfig{.{ .name = "a.txt", .kind = .file }};
    var failing_fake = FakeFileSystem{
        .list_path = "/src",
        .entries = &file_entries,
        .read_path = "/src/a.txt",
        .read_bytes = "data",
        .fail_atomic_write = true,
    };
    var failing_snapshot = FileTreeSnapshot.init(failing_fake.fileSystem());
    try std.testing.expectError(error.StorageFailure, failing_snapshot.capture(std.testing.allocator, "/src", "/snap", .{}));
    try std.testing.expectEqual(@as(usize, 1), failing_fake.atomic_write_calls);
    try std.testing.expectEqual(@as(usize, 0), failing_fake.delete_calls);
}
