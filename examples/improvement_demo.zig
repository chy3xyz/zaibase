//! Demonstrates the self-improvement loop:
//! experiences → insights → improvement proposals → evaluation → ledger.

const std = @import("std");
const zaibase = @import("zaibase");

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();

    var store = zaibase.evolution.NativeExperienceStore.init(allocator, 64);
    defer store.deinit();

    // Three successes and one failure for the same action.
    try store.record(.{
        .id = "exp_01",
        .action = "tool.repo.health",
        .context_json = "{}",
        .outcome = .success,
        .reward = 0.9,
    });
    try store.record(.{
        .id = "exp_02",
        .action = "tool.repo.health",
        .context_json = "{}",
        .outcome = .success,
        .reward = 0.8,
    });
    try store.record(.{
        .id = "exp_03",
        .action = "tool.repo.health",
        .context_json = "{}",
        .outcome = .success,
        .reward = 0.85,
    });
    try store.record(.{
        .id = "exp_04",
        .action = "tool.repo.health",
        .context_json = "{}",
        .outcome = .failure,
        .reward = 0.1,
    });

    var learner = zaibase.evolution.SimpleLearner.init(allocator, &store);

    // The built-in evaluator judges a proposal by the historical success rate
    // of the action it targets.
    var evaluator = zaibase.HistoricalRateEvaluator.init(&store);

    var loop = zaibase.SelfImprovementLoop.init(
        allocator,
        learner.asLearner(),
        evaluator.asEvaluator(),
        .{ .max_rounds = 2, .min_score = 0.5, .target_accepted = 1 },
    );

    var report = try loop.run();
    defer report.deinit(allocator);

    try std.Io.File.stdout().writeStreamingAll(io, "rounds: ");
    var rounds_buffer: [32]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, std.fmt.bufPrint(&rounds_buffer, "{d}", .{report.rounds}) catch "0");
    try std.Io.File.stdout().writeStreamingAll(io, "\n");

    for (report.proposals) |record| {
        try std.Io.File.stdout().writeStreamingAll(io, record.status.asText());
        try std.Io.File.stdout().writeStreamingAll(io, " ");
        try std.Io.File.stdout().writeStreamingAll(io, record.proposal.id);
        try std.Io.File.stdout().writeStreamingAll(io, ": ");
        try std.Io.File.stdout().writeStreamingAll(io, record.proposal.change);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    }
}
