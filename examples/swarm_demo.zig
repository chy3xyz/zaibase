//! Demonstrates swarm coordination: parallel fan-out with failure isolation,
//! shared blackboard state, snapshot/resume, cooperative cancellation, a
//! deterministic majority vote and a hierarchical review team.

const std = @import("std");
const zaibase = @import("zaibase");

/// A scripted agent: in a real product this would wrap a provider call.
const ScriptedAgent = struct {
    role: []const u8,
    reply: []const u8,
    failures_remaining: usize = 0,
    calls: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const zaibase.SwarmContext) anyerror![]u8 {
        const self: *ScriptedAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;

        // The blackboard copies keys/values and serializes access, so parallel
        // agents can record their contributions safely.
        try ctx.blackboard.put(self.role, self.reply);

        if (self.calls <= self.failures_remaining) return error.AgentUnavailable;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *ScriptedAgent) zaibase.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

fn write(io: std.Io, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();

    // Phase 1: parallel fan-out. One agent fails; the others still run and the
    // failure is reported in the result instead of aborting the swarm. Outputs
    // stay in registration order even though agents finish in any order.
    var swarm = zaibase.Swarm.init(allocator);
    defer swarm.deinit();
    swarm.strategy = .fan_out;
    swarm.parallel = true;
    swarm.max_concurrency = 2; // cap the worker pool size

    var planner = ScriptedAgent{ .role = "planner", .reply = "step 1: gather context" };
    var critic = ScriptedAgent{ .role = "critic", .reply = "step 2: challenge the plan" };
    var researcher = ScriptedAgent{ .role = "researcher", .reply = "step 3: collect sources", .failures_remaining = 1 };
    try swarm.register(planner.agent());
    try swarm.register(critic.agent());
    try swarm.register(researcher.agent());

    var result = try swarm.run(.{
        .id = "swarm_demo_01",
        .instruction = "design a rollout plan",
    });
    defer result.deinit(allocator);

    try write(io, "fan_out (parallel=true):\n");
    for (result.outputs) |output| {
        try write(io, "  ");
        try write(io, output.role);
        try write(io, ": ");
        try write(io, output.content);
        try write(io, "\n");
    }
    for (result.failed) |failure| {
        var line_buffer: [160]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buffer, "  failed {s}: {s} (attempts={d})\n", .{
            failure.role,
            failure.error_name,
            failure.attempts,
        });
        try write(io, line);
    }

    // Phase 2: resume from a snapshot. The snapshot records the completed
    // planner/critic outputs and the researcher failure; runResuming skips the
    // completed roles and retries only the researcher.
    var snapshot = try zaibase.SwarmSnapshot.fromResult(allocator, "swarm_demo_01", swarm.strategy, &result);
    defer snapshot.deinit(allocator);

    var resumed = try swarm.runResuming(.{
        .id = "swarm_demo_01",
        .instruction = "design a rollout plan",
    }, &snapshot);
    defer resumed.deinit(allocator);

    try write(io, "\nresumed fan_out (completed roles skipped):\n");
    for (resumed.outputs) |output| {
        try write(io, "  ");
        try write(io, output.role);
        try write(io, ": ");
        try write(io, output.content);
        try write(io, "\n");
    }

    // Phase 3: majority vote. Ties (if any) resolve to the earliest registered
    // output, so the consensus is deterministic.
    var vote_swarm = zaibase.Swarm.init(allocator);
    defer vote_swarm.deinit();
    vote_swarm.strategy = .vote;

    var reviewer_a = ScriptedAgent{ .role = "reviewer_a", .reply = "ship it" };
    var reviewer_b = ScriptedAgent{ .role = "reviewer_b", .reply = "ship it" };
    var reviewer_c = ScriptedAgent{ .role = "reviewer_c", .reply = "revise" };
    try vote_swarm.register(reviewer_a.agent());
    try vote_swarm.register(reviewer_b.agent());
    try vote_swarm.register(reviewer_c.agent());

    var vote_result = try vote_swarm.run(.{
        .id = "swarm_demo_02",
        .instruction = "approve the rollout plan?",
    });
    defer vote_result.deinit(allocator);

    try write(io, "\nvote consensus: ");
    try write(io, vote_result.consensus orelse "");
    try write(io, "\n");

    // Phase 4: cooperative cancellation. The agent asks the swarm to cancel and
    // returns error.AgentCancelled, so the run aborts with error.SwarmCancelled
    // instead of recording an ordinary failure.
    var cancel_swarm = zaibase.Swarm.init(allocator);
    defer cancel_swarm.deinit();
    var cancelling = CancellingAgent{ .swarm = &cancel_swarm, .role = "starter" };
    try cancel_swarm.register(cancelling.agent());
    if (cancel_swarm.run(.{ .id = "swarm_demo_03", .instruction = "cancel me" })) |value| {
        var ignored = value;
        ignored.deinit(allocator);
    } else |err| {
        try write(io, "\ncancelled run: ");
        try write(io, @errorName(err));
        try write(io, "\n");
    }

    // Phase 5: hierarchical team. A child swarm is wrapped as one agent of
    // an outer swarm, so the parent treats a whole review team as a single
    // participant and receives the child consensus.
    var team_swarm = zaibase.Swarm.init(allocator);
    defer team_swarm.deinit();
    team_swarm.strategy = .fan_out;
    var review_team = zaibase.SwarmTeam{
        .swarm = &vote_swarm,
        .role = "reviewers",
        .label = "Review Team",
    };
    try team_swarm.register(review_team.agent());

    var team_result = try team_swarm.run(.{
        .id = "swarm_demo_04",
        .instruction = "approve the rollout plan?",
    });
    defer team_result.deinit(allocator);

    try write(io, "\nhierarchical team consensus: ");
    try write(io, team_result.consensus orelse "");
    try write(io, "\n");
}

/// An agent that cancels its swarm and bails out cooperatively.
const CancellingAgent = struct {
    swarm: *zaibase.Swarm,
    role: []const u8,

    fn run(ptr: *anyopaque, ctx: *const zaibase.SwarmContext) anyerror![]u8 {
        const self: *CancellingAgent = @ptrCast(@alignCast(ptr));
        self.swarm.cancel();
        if (ctx.isCancelled()) return error.AgentCancelled;
        return ctx.allocator.dupe(u8, "never");
    }

    fn agent(self: *CancellingAgent) zaibase.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};
