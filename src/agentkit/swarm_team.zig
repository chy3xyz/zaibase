//! A swarm agent backed by a child swarm (hierarchical team composition).
//!
//! `SwarmTeam` adapts a `*Swarm` to the `SwarmAgent` vtable so a parent swarm
//! can treat a whole sub-swarm as one participant (supervisor / team-of-teams
//! patterns). Task decomposition and prompt assembly stay in the product
//! layer: the adapter only forwards the parent task and returns the child
//! consensus.

const std = @import("std");
const swarm = @import("swarm.zig");

/// A swarm agent that runs a child swarm and returns its consensus.
///
/// The child swarm is borrowed and must outlive the team. Child results are
/// released with the child's allocator; the text returned to the parent is
/// copied with the parent context's allocator.
pub const SwarmTeam = struct {
    /// Child swarm executed for every parent task.
    swarm: *swarm.Swarm,
    /// Role the team is registered under in the parent swarm.
    role: []const u8,
    /// Human readable label (optional).
    label: []const u8 = "",
    /// When true and the parent context carries a `previous_output`, the
    /// nested task's `context_json` is replaced with
    /// `{"previous_output":<json string>}` so the child swarm can read the
    /// chained text. Without a previous output the task is forwarded as-is.
    include_previous: bool = false,

    const Self = @This();

    /// Expose the team through the parent swarm's agent interface.
    pub fn agent(self: *Self) swarm.SwarmAgent {
        return .{
            .role = self.role,
            .label = self.label,
            .ptr = @ptrCast(self),
            .vtable = &.{ .run = run },
        };
    }

    /// Run the child swarm. Parent cancellation is checked before starting and
    /// after the child finishes; a child that was cancelled itself surfaces as
    /// `error.AgentCancelled` so the parent aborts with `error.SwarmCancelled`.
    fn run(ptr: *anyopaque, ctx: *const swarm.SwarmContext) anyerror![]u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (ctx.isCancelled()) return error.AgentCancelled;

        var task = ctx.task;
        var owned_context: ?[]u8 = null;
        defer if (owned_context) |buffer| ctx.allocator.free(buffer);

        if (self.include_previous) {
            if (ctx.previous_output) |previous| {
                var buffer: std.ArrayListUnmanaged(u8) = .empty;
                errdefer buffer.deinit(ctx.allocator);
                try buffer.appendSlice(ctx.allocator, "{\"previous_output\":");
                try buffer.print(ctx.allocator, "{f}", .{std.json.fmt(previous, .{})});
                try buffer.append(ctx.allocator, '}');
                owned_context = try buffer.toOwnedSlice(ctx.allocator);
                task.context_json = owned_context.?;
            }
        }

        var result = (if (ctx.budget) |budget|
            self.swarm.runWithBudget(task, budget)
        else
            self.swarm.run(task)) catch |err| {
            if (err == error.SwarmCancelled) return error.AgentCancelled;
            return err;
        };
        defer result.deinit(self.swarm.allocator);

        if (ctx.isCancelled()) return error.AgentCancelled;

        const consensus = result.consensus orelse return ctx.allocator.dupe(u8, "");
        return ctx.allocator.dupe(u8, consensus);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const TestAgent = struct {
    role: []const u8,
    reply: []const u8,
    calls: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const swarm.SwarmContext) anyerror![]u8 {
        const self: *TestAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *TestAgent) swarm.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

const ContextEchoAgent = struct {
    role: []const u8 = "reader",
    calls: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const swarm.SwarmContext) anyerror![]u8 {
        const self: *ContextEchoAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        return ctx.allocator.dupe(u8, ctx.task.context_json);
    }

    fn agent(self: *ContextEchoAgent) swarm.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

const FailingAgent = struct {
    role: []const u8 = "broken",

    fn run(_: *anyopaque, _: *const swarm.SwarmContext) anyerror![]u8 {
        return error.ChildBoom;
    }

    fn agent(self: *FailingAgent) swarm.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

const ChildCanceller = struct {
    child: *swarm.Swarm,
    role: []const u8 = "canceller",

    fn run(ptr: *anyopaque, ctx: *const swarm.SwarmContext) anyerror![]u8 {
        const self: *ChildCanceller = @ptrCast(@alignCast(ptr));
        self.child.cancel();
        if (ctx.isCancelled()) return error.AgentCancelled;
        return ctx.allocator.dupe(u8, "never");
    }

    fn agent(self: *ChildCanceller) swarm.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm team nests a child swarm as a parent agent" {
    // Child team A: vote swarm -> consensus "ship".
    var vote_swarm = swarm.Swarm.init(std.testing.allocator);
    defer vote_swarm.deinit();
    vote_swarm.strategy = .vote;
    var v1 = TestAgent{ .role = "v1", .reply = "ship" };
    var v2 = TestAgent{ .role = "v2", .reply = "ship" };
    var v3 = TestAgent{ .role = "v3", .reply = "revise" };
    try vote_swarm.register(v1.agent());
    try vote_swarm.register(v2.agent());
    try vote_swarm.register(v3.agent());
    var reviewers = SwarmTeam{ .swarm = &vote_swarm, .role = "reviewers" };

    // Child team B: sequential swarm -> "draft\n---\npolish".
    var seq_swarm = swarm.Swarm.init(std.testing.allocator);
    defer seq_swarm.deinit();
    seq_swarm.strategy = .sequential;
    var s1 = TestAgent{ .role = "writer", .reply = "draft" };
    var s2 = TestAgent{ .role = "editor", .reply = "polish" };
    try seq_swarm.register(s1.agent());
    try seq_swarm.register(s2.agent());
    var editors = SwarmTeam{ .swarm = &seq_swarm, .role = "editors" };

    // Parent swarm fans out to both teams.
    var parent = swarm.Swarm.init(std.testing.allocator);
    defer parent.deinit();
    parent.strategy = .fan_out;
    try parent.register(reviewers.agent());
    try parent.register(editors.agent());

    var result = try parent.run(.{ .id = "team_root", .instruction = "prepare release" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("reviewers", result.outputs[0].role);
    try std.testing.expectEqualStrings("ship", result.outputs[0].content);
    try std.testing.expectEqualStrings("editors", result.outputs[1].role);
    try std.testing.expectEqualStrings("draft\n---\npolish", result.outputs[1].content);
    try std.testing.expectEqualStrings("ship\n---\ndraft\n---\npolish", result.consensus.?);
    try std.testing.expectEqual(@as(usize, 1), v1.calls);
    try std.testing.expectEqual(@as(usize, 1), v3.calls);
    try std.testing.expectEqual(@as(usize, 1), s1.calls);
    try std.testing.expectEqual(@as(usize, 1), s2.calls);
}

test "swarm team forwards the parent previous output as json context" {
    var seed_inner = swarm.Swarm.init(std.testing.allocator);
    defer seed_inner.deinit();
    var seed = TestAgent{ .role = "seed", .reply = "seed \"quoted\" text" };
    try seed_inner.register(seed.agent());
    var seed_team = SwarmTeam{ .swarm = &seed_inner, .role = "seed_team" };

    var echo_inner = swarm.Swarm.init(std.testing.allocator);
    defer echo_inner.deinit();
    var echo = ContextEchoAgent{};
    try echo_inner.register(echo.agent());
    var echo_team = SwarmTeam{ .swarm = &echo_inner, .role = "echo_team", .include_previous = true };

    var parent = swarm.Swarm.init(std.testing.allocator);
    defer parent.deinit();
    parent.strategy = .sequential;
    try parent.register(seed_team.agent());
    try parent.register(echo_team.agent());

    var result = try parent.run(.{ .id = "team_chain", .instruction = "chain", .context_json = "{\"seed\":true}" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("seed \"quoted\" text", result.outputs[0].content);
    try std.testing.expectEqualStrings("{\"previous_output\":\"seed \\\"quoted\\\" text\"}", result.outputs[1].content);
}

test "swarm team propagates child failures and cancellation" {
    // A strict child aborts; the parent records the failure instead.
    var strict_child = swarm.Swarm.init(std.testing.allocator);
    defer strict_child.deinit();
    strict_child.continue_on_error = false;
    var broken = FailingAgent{};
    try strict_child.register(broken.agent());
    var strict_team = SwarmTeam{ .swarm = &strict_child, .role = "strict" };

    var parent = swarm.Swarm.init(std.testing.allocator);
    defer parent.deinit();
    try parent.register(strict_team.agent());
    var failed_result = try parent.run(.{ .id = "team_fail", .instruction = "fail" });
    defer failed_result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), failed_result.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), failed_result.failed.len);
    try std.testing.expectEqualStrings("strict", failed_result.failed[0].role);
    try std.testing.expectEqualStrings("ChildBoom", failed_result.failed[0].error_name);

    // A cancelled child maps to AgentCancelled, aborting the parent with
    // SwarmCancelled even though continue_on_error is true.
    var cancel_child = swarm.Swarm.init(std.testing.allocator);
    defer cancel_child.deinit();
    var canceller = ChildCanceller{ .child = &cancel_child };
    try cancel_child.register(canceller.agent());
    var cancel_team = SwarmTeam{ .swarm = &cancel_child, .role = "cancel_team" };
    var cancel_parent = swarm.Swarm.init(std.testing.allocator);
    defer cancel_parent.deinit();
    try cancel_parent.register(cancel_team.agent());
    try std.testing.expectError(error.SwarmCancelled, cancel_parent.run(.{ .id = "team_cancel", .instruction = "cancel" }));
}

test "swarm team skips the child when the parent context is already cancelled" {
    var child = swarm.Swarm.init(std.testing.allocator);
    defer child.deinit();
    var member = TestAgent{ .role = "member", .reply = "never" };
    try child.register(member.agent());

    var team = SwarmTeam{ .swarm = &child, .role = "team" };
    var token = swarm.CancelToken{};
    token.cancel();
    var blackboard = swarm.Blackboard.init(std.testing.allocator);
    defer blackboard.deinit();

    const ctx = swarm.SwarmContext{
        .allocator = std.testing.allocator,
        .task = .{ .id = "cancelled_team", .instruction = "do not run" },
        .blackboard = &blackboard,
        .role = "team",
        .cancel = &token,
    };
    const team_agent = team.agent();
    try std.testing.expectError(error.AgentCancelled, team_agent.run(&ctx));
    try std.testing.expectEqual(@as(usize, 0), member.calls);
}

test "swarm team releases child results with the child allocator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var child = swarm.Swarm.init(arena.allocator());
    defer child.deinit();
    child.strategy = .sequential;
    var member = TestAgent{ .role = "member", .reply = "child output" };
    try child.register(member.agent());
    var team = SwarmTeam{ .swarm = &child, .role = "child_team" };

    var parent = swarm.Swarm.init(std.testing.allocator);
    defer parent.deinit();
    try parent.register(team.agent());

    var result = try parent.run(.{ .id = "team_alloc", .instruction = "allocate" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("child output", result.outputs[0].content);
    try std.testing.expectEqualStrings("child output", result.consensus.?);
}

const SpendAgent = struct {
    role: []const u8,
    reply: []const u8,
    spend: u64,
    calls: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const swarm.SwarmContext) anyerror![]u8 {
        const self: *SpendAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        ctx.chargeTokens(self.spend);
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *SpendAgent) swarm.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm team shares the parent token budget" {
    var child = swarm.Swarm.init(std.testing.allocator);
    defer child.deinit();
    child.strategy = .sequential;
    var c1 = SpendAgent{ .role = "c1", .reply = "c1", .spend = 6 };
    var c2 = SpendAgent{ .role = "c2", .reply = "c2", .spend = 6 };
    var c3 = SpendAgent{ .role = "c3", .reply = "c3", .spend = 6 };
    try child.register(c1.agent());
    try child.register(c2.agent());
    try child.register(c3.agent());

    var team = SwarmTeam{ .swarm = &child, .role = "team" };
    var follower = SpendAgent{ .role = "follower", .reply = "after", .spend = 0 };
    var parent = swarm.Swarm.init(std.testing.allocator);
    defer parent.deinit();
    parent.strategy = .sequential;
    parent.token_budget = 10;
    try parent.register(team.agent());
    try parent.register(follower.agent());

    var result = try parent.run(.{ .id = "team_budget", .instruction = "work" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.budget_exhausted);
    try std.testing.expectEqual(@as(u64, 12), result.tokens_used);
    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("team", result.outputs[0].role);
    try std.testing.expectEqualStrings("c1\n---\nc2", result.outputs[0].content);
    try std.testing.expectEqual(@as(usize, 1), c1.calls);
    try std.testing.expectEqual(@as(usize, 1), c2.calls);
    try std.testing.expectEqual(@as(usize, 0), c3.calls);
    try std.testing.expectEqual(@as(usize, 0), follower.calls);
}
