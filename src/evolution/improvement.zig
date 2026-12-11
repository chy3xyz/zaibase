//! Self-improvement loop substrate (RSI).
//!
//! Closes the loop between *experience* and *changed behaviour*:
//!
//!   experiences → insights → improvement proposals → evaluation → ledger
//!
//! The framework owns the loop mechanics and the safety bounds. It never
//! decides what to change and never rewrites code on its own: a proposal is
//! plain data, and it only becomes "accepted" when an external evaluator says
//! so. Applying an accepted proposal is the product's job, through the
//! optional `on_accepted` callback.

const std = @import("std");
const core = @import("../core/root.zig");
const runtime = @import("../runtime/root.zig");
const learner_mod = @import("learner.zig");
const exp_mod = @import("experience.zig");

/// Lifecycle of a single improvement proposal.
pub const ProposalStatus = enum {
    /// Evaluated, but not accepted.
    rejected,
    /// Accepted by the evaluator.
    accepted,
    /// Not evaluated (budget exhausted, loop stopped early).
    deferred,

    pub fn asText(self: ProposalStatus) []const u8 {
        return switch (self) {
            .rejected => "rejected",
            .accepted => "accepted",
            .deferred => "deferred",
        };
    }
};

/// A proposed change to the behaviour of the system.
///
/// All fields are borrowed for the duration of the evaluation.
pub const ImprovementProposal = struct {
    /// Stable identifier, e.g. "r0-i2".
    id: []const u8,
    /// Where the proposal came from (an insight title, an action name, ...).
    source: []const u8,
    /// What should change.
    change: []const u8,
    /// What the change targets (a tool id, a policy name, ...).
    target: []const u8,
    /// Metric the proposal is expected to improve.
    metric: []const u8 = "success_rate",
};

/// Verdict of an evaluation.
pub const EvaluationOutcome = struct {
    /// Whether the proposal may be applied.
    accepted: bool = false,
    /// Quality of the proposal, typically 0.0 - 1.0.
    score: f64 = 0.0,
    /// Why the proposal was accepted or rejected.
    reason: []const u8 = "",
};

/// Evaluates improvement proposals.
///
/// The evaluator is the gate that keeps the loop safe: without a positive
/// verdict nothing is accepted.
pub const ImprovementEvaluator = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        evaluate: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, proposal: ImprovementProposal) anyerror!EvaluationOutcome,
    };

    pub fn evaluate(self: ImprovementEvaluator, allocator: std.mem.Allocator, proposal: ImprovementProposal) anyerror!EvaluationOutcome {
        return self.vtable.evaluate(self.ptr, allocator, proposal);
    }
};

/// A proposal together with its verdict. Owns its strings.
pub const ProposalRecord = struct {
    proposal: ImprovementProposal,
    status: ProposalStatus = .deferred,
    score: f64 = 0.0,
    reason: []const u8 = "",
    /// Round the proposal was produced in.
    round: usize = 0,

    pub fn deinit(self: *ProposalRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.proposal.id);
        allocator.free(self.proposal.source);
        allocator.free(self.proposal.change);
        allocator.free(self.proposal.target);
        allocator.free(self.proposal.metric);
        if (self.reason.len > 0) allocator.free(self.reason);
    }
};

/// Why the improvement loop stopped.
pub const StopReason = enum {
    /// Every configured round was executed.
    rounds_exhausted,
    /// The learner produced no further insights.
    no_insights,
    /// Enough proposals were accepted.
    target_reached,
    /// The evaluator failed.
    evaluation_failed,
};

/// Result of an improvement run.
pub const ImprovementReport = struct {
    /// Rounds that were executed.
    rounds: usize = 0,
    /// Every proposal the loop produced.
    proposals: []ProposalRecord = &.{},
    accepted_count: usize = 0,
    rejected_count: usize = 0,
    deferred_count: usize = 0,
    stop_reason: StopReason = .rounds_exhausted,

    pub fn deinit(self: *ImprovementReport, allocator: std.mem.Allocator) void {
        for (self.proposals) |*record| record.deinit(allocator);
        allocator.free(self.proposals);
    }
};

/// Bounds of an improvement run.
pub const ImprovementConfig = struct {
    /// Maximum number of learner rounds.
    max_rounds: usize = 3,
    /// Maximum number of proposals produced per round.
    max_proposals_per_round: usize = 8,
    /// Minimum score an evaluator must report to accept a proposal.
    min_score: f64 = 0.5,
    /// Stop early once this many proposals have been accepted.
    target_accepted: usize = 1,
};

/// Evaluator that judges a proposal by the historical success rate of the
/// action it targets.
///
/// "continue using" is accepted when the action performs well, "review or
/// replace" when it performs badly — the evaluator verifies that the
/// historical evidence still supports the suggestion.
pub const HistoricalRateEvaluator = struct {
    store: *exp_mod.NativeExperienceStore,
    /// How many recent experiences are inspected.
    window: usize = 50,
    /// Rate above which "keep using it" is considered justified.
    min_rate: f64 = 0.5,

    const Self = @This();

    pub fn init(store: *exp_mod.NativeExperienceStore) Self {
        return .{ .store = store };
    }

    pub fn asEvaluator(self: *Self) ImprovementEvaluator {
        return .{ .ptr = @ptrCast(self), .vtable = &.{ .evaluate = evaluate } };
    }

    fn evaluate(ptr: *anyopaque, allocator: std.mem.Allocator, proposal: ImprovementProposal) !EvaluationOutcome {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const recent = try self.store.recent(allocator, self.window);
        defer {
            for (recent) |*experience| experience.deinit(allocator);
            allocator.free(recent);
        }

        var total: usize = 0;
        var success: usize = 0;
        for (recent) |experience| {
            if (!std.mem.eql(u8, experience.action, proposal.target)) continue;
            total += 1;
            if (experience.outcome.isPositive()) success += 1;
        }

        if (total == 0) {
            return .{ .accepted = false, .score = 0.0, .reason = "no samples for the target" };
        }

        const rate = @as(f64, @floatFromInt(success)) / @as(f64, @floatFromInt(total));
        const keeps_going = std.mem.startsWith(u8, proposal.change, "continue");
        const accepted = if (keeps_going) rate >= self.min_rate else rate < self.min_rate;

        return .{
            .accepted = accepted,
            .score = rate,
            .reason = "historical success rate",
        };
    }
};

/// Drives the improvement loop.
pub const SelfImprovementLoop = struct {
    allocator: std.mem.Allocator,
    /// Produces the insights the proposals are derived from.
    learner: learner_mod.Learner,
    /// Gates every proposal.
    evaluator: ImprovementEvaluator,
    config: ImprovementConfig = .{},
    /// Optional hook so the product can apply an accepted proposal.
    on_accepted: ?*const fn (ctx: ?*anyopaque, proposal: ImprovementProposal) void = null,
    on_accepted_ctx: ?*anyopaque = null,
    event_bus: ?runtime.EventBus = null,
    logger: ?*core.logging.Logger = null,

    const Self = @This();

    pub fn init(
        allocator: std.mem.Allocator,
        learner: learner_mod.Learner,
        evaluator: ImprovementEvaluator,
        config: ImprovementConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .learner = learner,
            .evaluator = evaluator,
            .config = config,
        };
    }

    /// Run the loop and return the ledger of evaluated proposals.
    pub fn run(self: *Self) !ImprovementReport {
        var report = ImprovementReport{};
        errdefer report.deinit(self.allocator);

        var ledger: std.ArrayListUnmanaged(ProposalRecord) = .empty;
        errdefer {
            for (ledger.items) |*record| record.deinit(self.allocator);
            ledger.deinit(self.allocator);
        }

        var round: usize = 0;
        while (round < self.config.max_rounds) : (round += 1) {
            const insights = try self.learner.insights(self.allocator, self.config.max_proposals_per_round);
            defer {
                for (insights) |*insight| insight.deinit(self.allocator);
                self.allocator.free(insights);
            }

            if (insights.len == 0) {
                report.stop_reason = .no_insights;
                break;
            }

            for (insights, 0..) |insight, index| {
                var id_buffer: [32]u8 = undefined;
                const proposal_id = std.fmt.bufPrint(&id_buffer, "r{d}-i{d}", .{ round, index }) catch "proposal";

                const proposal = ImprovementProposal{
                    .id = proposal_id,
                    .source = insight.title,
                    .change = insight.suggestion,
                    .target = insight.action,
                    .metric = "success_rate",
                };

                const outcome = self.evaluator.evaluate(self.allocator, proposal) catch {
                    report.stop_reason = .evaluation_failed;
                    break;
                };

                const accepted = outcome.accepted and outcome.score >= self.config.min_score;
                var record = try self.ownProposal(proposal, outcome.reason);
                record.status = if (accepted) .accepted else .rejected;
                record.score = outcome.score;
                record.round = round;

                if (accepted) {
                    report.accepted_count += 1;
                    if (self.on_accepted) |hook| hook(self.on_accepted_ctx, proposal);
                } else {
                    report.rejected_count += 1;
                }

                try ledger.append(self.allocator, record);
            }

            report.rounds = round + 1;
            var round_buffer: [32]u8 = undefined;
            const round_text = std.fmt.bufPrint(&round_buffer, "{d}", .{round}) catch "0";
            try self.emit("evolution.improvement.round", .{.{ .key = "round", .value = round_text }});

            if (self.on_accepted != null and report.accepted_count >= self.config.target_accepted) {
                report.stop_reason = .target_reached;
                break;
            }

            if (report.stop_reason == .evaluation_failed) break;
        }

        if (report.stop_reason == .rounds_exhausted and report.rounds == 0) {
            report.stop_reason = .no_insights;
        }

        report.proposals = try ledger.toOwnedSlice(self.allocator);
        var accepted_buffer: [32]u8 = undefined;
        const accepted_text = std.fmt.bufPrint(&accepted_buffer, "{d}", .{report.accepted_count}) catch "0";
        try self.emit("evolution.improvement.completed", .{.{ .key = "accepted", .value = accepted_text }});

        return report;
    }

    /// Copy a proposal and its verdict into owned storage.
    fn ownProposal(self: *Self, proposal: ImprovementProposal, reason: []const u8) !ProposalRecord {
        return .{
            .proposal = .{
                .id = try self.allocator.dupe(u8, proposal.id),
                .source = try self.allocator.dupe(u8, proposal.source),
                .change = try self.allocator.dupe(u8, proposal.change),
                .target = try self.allocator.dupe(u8, proposal.target),
                .metric = try self.allocator.dupe(u8, proposal.metric),
            },
            .reason = if (reason.len > 0) try self.allocator.dupe(u8, reason) else "",
        };
    }

    fn emit(self: *Self, topic: []const u8, pairs: anytype) !void {
        if (self.event_bus) |bus| {
            var buffer: std.ArrayListUnmanaged(u8) = .empty;
            defer buffer.deinit(self.allocator);

            try buffer.append(self.allocator, '{');
            var first = true;
            inline for (pairs) |pair| {
                if (!first) try buffer.append(self.allocator, ',');
                first = false;
                try buffer.print(self.allocator, "\"{f}\":{f}", .{
                    std.json.fmt(pair.key, .{}),
                    std.json.fmt(pair.value, .{}),
                });
            }
            try buffer.append(self.allocator, '}');

            _ = try bus.publish(topic, buffer.items);
        }

        if (self.logger) |logger| {
            logger.child("evolution").child("improvement").info(topic, &.{});
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const TestLearner = struct {
    insight_count: usize = 1,

    fn insights(ptr: *anyopaque, allocator: std.mem.Allocator, limit: usize) anyerror![]learner_mod.Insight {
        const self: *TestLearner = @ptrCast(@alignCast(ptr));
        const count = @min(self.insight_count, limit);
        const produced = try allocator.alloc(learner_mod.Insight, count);
        for (produced, 0..) |*insight, index| {
            insight.* = .{
                .title = try std.fmt.allocPrint(allocator, "insight-{d}", .{index}),
                .action = try allocator.dupe(u8, "tool.test"),
                .sample_count = 10,
                .success_rate = 0.2,
                .suggestion = try allocator.dupe(u8, "review or replace"),
            };
        }
        return produced;
    }
};

const TestEvaluator = struct {
    accept: bool = true,
    score: f64 = 0.9,
    calls: usize = 0,

    fn evaluate(ptr: *anyopaque, allocator: std.mem.Allocator, proposal: ImprovementProposal) anyerror!EvaluationOutcome {
        const self: *TestEvaluator = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        _ = allocator;
        _ = proposal;
        return .{ .accepted = self.accept, .score = self.score, .reason = "test" };
    }
};

test "improvement loop accepts proposals above the score threshold" {
    var learner = TestLearner{ .insight_count = 2 };
    var evaluator = TestEvaluator{ .accept = true, .score = 0.9 };

    var loop = SelfImprovementLoop.init(
        std.testing.allocator,
        .{ .ptr = @ptrCast(&learner), .vtable = &.{ .insights = TestLearner.insights } },
        .{ .ptr = @ptrCast(&evaluator), .vtable = &.{ .evaluate = TestEvaluator.evaluate } },
        .{ .max_rounds = 1, .min_score = 0.5, .target_accepted = 99 },
    );

    var report = try loop.run();
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), report.proposals.len);
    try std.testing.expectEqual(@as(usize, 2), report.accepted_count);
    try std.testing.expectEqual(@as(usize, 0), report.rejected_count);
    try std.testing.expectEqual(ProposalStatus.accepted, report.proposals[0].status);
    try std.testing.expectEqualStrings("insight-0", report.proposals[0].proposal.source);
}

test "improvement loop rejects proposals below the score threshold" {
    var learner = TestLearner{ .insight_count = 1 };
    var evaluator = TestEvaluator{ .accept = true, .score = 0.2 };

    var loop = SelfImprovementLoop.init(
        std.testing.allocator,
        .{ .ptr = @ptrCast(&learner), .vtable = &.{ .insights = TestLearner.insights } },
        .{ .ptr = @ptrCast(&evaluator), .vtable = &.{ .evaluate = TestEvaluator.evaluate } },
        .{ .max_rounds = 1, .min_score = 0.5, .target_accepted = 99 },
    );

    var report = try loop.run();
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), report.rejected_count);
    try std.testing.expectEqual(@as(usize, 0), report.accepted_count);
    try std.testing.expectEqual(ProposalStatus.rejected, report.proposals[0].status);
}

test "improvement loop stops when no insights are available" {
    var learner = TestLearner{ .insight_count = 0 };
    var evaluator = TestEvaluator{};

    var loop = SelfImprovementLoop.init(
        std.testing.allocator,
        .{ .ptr = @ptrCast(&learner), .vtable = &.{ .insights = TestLearner.insights } },
        .{ .ptr = @ptrCast(&evaluator), .vtable = &.{ .evaluate = TestEvaluator.evaluate } },
        .{ .max_rounds = 3 },
    );

    var report = try loop.run();
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(StopReason.no_insights, report.stop_reason);
    try std.testing.expectEqual(@as(usize, 0), report.proposals.len);
    try std.testing.expectEqual(@as(usize, 0), evaluator.calls);
}

test "improvement loop bounds the number of rounds" {
    var learner = TestLearner{ .insight_count = 1 };
    var evaluator = TestEvaluator{ .accept = false };

    var loop = SelfImprovementLoop.init(
        std.testing.allocator,
        .{ .ptr = @ptrCast(&learner), .vtable = &.{ .insights = TestLearner.insights } },
        .{ .ptr = @ptrCast(&evaluator), .vtable = &.{ .evaluate = TestEvaluator.evaluate } },
        .{ .max_rounds = 2, .min_score = 0.5, .target_accepted = 99 },
    );

    var report = try loop.run();
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), report.rounds);
    try std.testing.expectEqual(@as(usize, 2), report.proposals.len);
}

test "historical rate evaluator scores proposals by past performance" {
    var store = exp_mod.NativeExperienceStore.init(std.testing.allocator, 16);
    defer store.deinit();

    try store.record(.{ .id = "e1", .action = "tool.good", .context_json = "{}", .outcome = .success });
    try store.record(.{ .id = "e2", .action = "tool.good", .context_json = "{}", .outcome = .success });
    try store.record(.{ .id = "e3", .action = "tool.bad", .context_json = "{}", .outcome = .failure });

    var evaluator = HistoricalRateEvaluator.init(&store);

    const keep = try evaluator.asEvaluator().evaluate(std.testing.allocator, .{
        .id = "p1",
        .source = "tool.good success rate",
        .change = "continue using",
        .target = "tool.good",
    });
    try std.testing.expect(keep.accepted);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), keep.score, 0.001);

    const replace = try evaluator.asEvaluator().evaluate(std.testing.allocator, .{
        .id = "p2",
        .source = "tool.bad success rate",
        .change = "review or replace",
        .target = "tool.bad",
    });
    try std.testing.expect(replace.accepted);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), replace.score, 0.001);

    const unknown = try evaluator.asEvaluator().evaluate(std.testing.allocator, .{
        .id = "p3",
        .source = "unknown",
        .change = "continue using",
        .target = "tool.unknown",
    });
    try std.testing.expect(!unknown.accepted);
    try std.testing.expectEqualStrings("no samples for the target", unknown.reason);
}

test "improvement loop notifies the product about accepted proposals" {
    var learner = TestLearner{ .insight_count = 1 };
    var evaluator = TestEvaluator{ .accept = true, .score = 1.0 };
    var accepted_count: usize = 0;

    var loop = SelfImprovementLoop.init(
        std.testing.allocator,
        .{ .ptr = @ptrCast(&learner), .vtable = &.{ .insights = TestLearner.insights } },
        .{ .ptr = @ptrCast(&evaluator), .vtable = &.{ .evaluate = TestEvaluator.evaluate } },
        .{ .max_rounds = 1, .min_score = 0.5, .target_accepted = 1 },
    );
    loop.on_accepted = struct {
        fn hook(ctx: ?*anyopaque, proposal: ImprovementProposal) void {
            const counter: *usize = @ptrCast(@alignCast(ctx orelse return));
            counter.* += 1;
            _ = proposal;
        }
    }.hook;
    loop.on_accepted_ctx = @ptrCast(&accepted_count);

    var report = try loop.run();
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), accepted_count);
    try std.testing.expectEqual(StopReason.target_reached, report.stop_reason);
}
