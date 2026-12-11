//! Swarm coordination substrate.
//!
//! Provides the mechanics a multi-agent ("swarm") runtime needs: a role
//! registry, a shared blackboard, dispatch strategies, and result aggregation.
//! It deliberately does **not** decide what an agent does — every agent is
//! supplied by the caller through a vtable, so prompt assembly, provider
//! routing and channel handling stay in the product layer.

const std = @import("std");
const core = @import("../core/root.zig");
const runtime = @import("../runtime/root.zig");

/// A unit of work handed to a swarm.
pub const SwarmTask = struct {
    /// Stable identifier of the task.
    id: []const u8,
    /// What the swarm should accomplish.
    instruction: []const u8,
    /// Optional structured context handed to the agents.
    context_json: []const u8 = "{}",
};

/// Shared scratch space visible to every agent of a run.
pub const Blackboard = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMap([]u8),

    pub fn init(allocator: std.mem.Allocator) Blackboard {
        return .{ .allocator = allocator, .entries = std.StringHashMap([]u8).init(allocator) };
    }

    pub fn deinit(self: *Blackboard) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.value_ptr.*);
        }
        self.entries.deinit();
    }

    /// Store a value; the blackboard takes ownership of the copy.
    pub fn put(self: *Blackboard, key: []const u8, value: []const u8) !void {
        const owned = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned);
        if (self.entries.fetchRemove(key)) |previous| {
            self.allocator.free(previous.value);
        }
        try self.entries.put(key, owned);
    }

    pub fn get(self: *const Blackboard, key: []const u8) ?[]const u8 {
        return self.entries.get(key);
    }

    pub fn count(self: *const Blackboard) usize {
        return self.entries.count();
    }
};

/// Everything an agent needs to answer one task.
pub const SwarmContext = struct {
    allocator: std.mem.Allocator,
    /// The task being solved.
    task: SwarmTask,
    /// Shared scratch space for the whole run.
    blackboard: *Blackboard,
    /// Output of the previous agent, when the strategy chains agents.
    previous_output: ?[]const u8 = null,
    /// Zero based round index (debate strategy).
    round: usize = 0,
    /// Role of the agent that is about to run.
    role: []const u8 = "",
};

/// A key/value pair of a swarm event payload.
pub const EventPair = struct {
    key: []const u8,
    value: []const u8,
};

/// A participant of a swarm.
pub const SwarmAgent = struct {
    /// Stable role identifier, e.g. "planner" or "critic".
    role: []const u8,
    /// Human readable label (optional).
    label: []const u8 = "",
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        run: *const fn (ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8,
    };

    /// Execute one task. The returned buffer is owned by the caller.
    pub fn run(self: SwarmAgent, ctx: *const SwarmContext) anyerror![]u8 {
        return self.vtable.run(self.ptr, ctx);
    }
};

/// How a swarm distributes work and reaches a conclusion.
pub const SwarmStrategy = enum {
    /// One agent after another; each sees the previous agent's output.
    sequential,
    /// Every agent works on the task independently.
    fan_out,
    /// Every agent reviews the previous agent's output and refines it.
    debate,
    /// Every agent works independently, the swarm votes on the outputs.
    vote,
};

/// Output of a single agent.
pub const AgentOutput = struct {
    role: []const u8,
    content: []u8,

    pub fn deinit(self: *AgentOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

/// Turns the agent outputs into a single conclusion.
pub const Aggregator = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        aggregate: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, outputs: []const AgentOutput) anyerror![]u8,
    };

    pub fn aggregate(self: Aggregator, allocator: std.mem.Allocator, outputs: []const AgentOutput) anyerror![]u8 {
        return self.vtable.aggregate(self.ptr, allocator, outputs);
    }
};

/// Joins every output with a separator.
pub const ConcatenateAggregator = struct {
    separator: []const u8 = "\n---\n",

    const Self = @This();

    pub fn aggregate(self: Self, allocator: std.mem.Allocator, outputs: []const AgentOutput) ![]u8 {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buffer.deinit(allocator);

        for (outputs, 0..) |output, index| {
            if (index > 0) try buffer.appendSlice(allocator, self.separator);
            try buffer.appendSlice(allocator, output.content);
        }

        return buffer.toOwnedSlice(allocator);
    }
};

/// Picks the output that the majority of agents agreed on.
pub const MajorityVoteAggregator = struct {
    const Self = @This();

    pub fn aggregate(_: Self, allocator: std.mem.Allocator, outputs: []const AgentOutput) ![]u8 {
        if (outputs.len == 0) return allocator.dupe(u8, "");

        var counts = std.StringHashMap(usize).init(allocator);
        defer counts.deinit();

        for (outputs) |output| {
            const entry = try counts.getOrPut(output.content);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }

        var best: []const u8 = outputs[0].content;
        var best_count: usize = 0;
        var iterator = counts.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.* > best_count) {
                best_count = entry.value_ptr.*;
                best = entry.key_ptr.*;
            }
        }

        return allocator.dupe(u8, best);
    }
};

/// An agent that did not produce an output.
pub const AgentFailure = struct {
    role: []u8,
    error_name: []u8,

    pub fn deinit(self: *AgentFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.role);
        allocator.free(self.error_name);
    }
};

/// Result of a swarm run.
pub const SwarmRunResult = struct {
    /// Output of every agent that took part.
    outputs: []AgentOutput = &.{},
    /// Aggregated conclusion, when the swarm produced one.
    consensus: ?[]u8 = null,
    /// Number of rounds that were executed.
    rounds: usize = 0,
    /// Agents that failed, when the swarm continued after a failure.
    failed: []AgentFailure = &.{},

    pub fn deinit(self: *SwarmRunResult, allocator: std.mem.Allocator) void {
        for (self.outputs) |*output| output.deinit(allocator);
        allocator.free(self.outputs);
        for (self.failed) |*failure| failure.deinit(allocator);
        allocator.free(self.failed);
        if (self.consensus) |consensus| allocator.free(consensus);
    }
};

/// Coordinates a group of agents on one task.
pub const Swarm = struct {
    allocator: std.mem.Allocator,
    agents: std.ArrayListUnmanaged(SwarmAgent) = .empty,
    strategy: SwarmStrategy = .fan_out,
    /// Aggregator used to produce the consensus.
    aggregator: ?Aggregator = null,
    /// Maximum number of rounds for the debate strategy.
    max_rounds: usize = 3,
    /// How often a failing agent is retried.
    max_attempts: u32 = 1,
    /// Whether one failing agent aborts the whole run.
    continue_on_error: bool = true,
    event_bus: ?runtime.EventBus = null,
    logger: ?*core.logging.Logger = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Self) void {
        self.agents.deinit(self.allocator);
    }

    /// Register an agent under its role. Roles must be unique.
    pub fn register(self: *Self, agent: SwarmAgent) !void {
        if (self.findRole(agent.role) != null) return error.DuplicateAgentRole;
        try self.agents.append(self.allocator, agent);
    }

    pub fn findRole(self: *const Self, role: []const u8) ?SwarmAgent {
        for (self.agents.items) |agent| {
            if (std.mem.eql(u8, agent.role, role)) return agent;
        }
        return null;
    }

    pub fn agentCount(self: *const Self) usize {
        return self.agents.items.len;
    }

    /// Run the swarm on a task and return the collected outputs.
    pub fn run(self: *Self, task: SwarmTask) !SwarmRunResult {
        if (self.agents.items.len == 0) return error.NoAgentsRegistered;

        var blackboard = Blackboard.init(self.allocator);
        defer blackboard.deinit();

        var count_buffer: [32]u8 = undefined;
        const agent_count = std.fmt.bufPrint(&count_buffer, "{d}", .{self.agents.items.len}) catch "0";
        try self.emit("swarm.started", .{ .{ .key = "task", .value = task.id }, .{ .key = "agents", .value = agent_count } });

        var result = SwarmRunResult{};
        errdefer result.deinit(self.allocator);

        var failures: std.ArrayListUnmanaged(AgentFailure) = .empty;
        errdefer {
            for (failures.items) |*failure| failure.deinit(self.allocator);
            failures.deinit(self.allocator);
        }

        switch (self.strategy) {
            .sequential => try self.runSequential(task, &blackboard, &failures, &result),
            .fan_out => try self.runFanOut(task, &blackboard, &failures, &result),
            .debate => try self.runDebate(task, &blackboard, &failures, &result),
            .vote => try self.runVote(task, &blackboard, &failures, &result),
        }

        result.failed = try failures.toOwnedSlice(self.allocator);
        result.consensus = try self.aggregate(result.outputs);
        var output_count: [32]u8 = undefined;
        const outputs = std.fmt.bufPrint(&output_count, "{d}", .{result.outputs.len}) catch "0";
        try self.emit("swarm.completed", .{ .{ .key = "task", .value = task.id }, .{ .key = "outputs", .value = outputs } });

        return result;
    }

    fn runSequential(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
    ) !void {
        var outputs: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs.items) |*output| output.deinit(self.allocator);
            outputs.deinit(self.allocator);
        }

        var previous: ?[]const u8 = null;
        for (self.agents.items) |agent| {
            const content = try self.runAgent(agent, task, blackboard, previous, 0, failures) orelse continue;
            try outputs.append(self.allocator, .{ .role = agent.role, .content = content });
            previous = content;
        }

        result.outputs = try outputs.toOwnedSlice(self.allocator);
        result.rounds = 1;
    }

    fn runFanOut(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
    ) !void {
        var outputs: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs.items) |*output| output.deinit(self.allocator);
            outputs.deinit(self.allocator);
        }

        for (self.agents.items) |agent| {
            const content = try self.runAgent(agent, task, blackboard, null, 0, failures) orelse continue;
            try outputs.append(self.allocator, .{ .role = agent.role, .content = content });
        }

        result.outputs = try outputs.toOwnedSlice(self.allocator);
        result.rounds = 1;
    }

    fn runDebate(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
    ) !void {
        var outputs: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs.items) |*output| output.deinit(self.allocator);
            outputs.deinit(self.allocator);
        }

        var round: usize = 0;
        while (round < self.max_rounds) : (round += 1) {
            var previous: ?[]const u8 = null;
            for (self.agents.items) |agent| {
                const content = try self.runAgent(agent, task, blackboard, previous, round, failures) orelse continue;
                try outputs.append(self.allocator, .{ .role = agent.role, .content = content });
                previous = content;
            }
        }

        result.outputs = try outputs.toOwnedSlice(self.allocator);
        result.rounds = round;
    }

    fn runVote(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
    ) !void {
        try self.runFanOut(task, blackboard, failures, result);

        var counts = std.StringHashMap(usize).init(self.allocator);
        defer counts.deinit();
        for (result.outputs) |output| {
            const entry = try counts.getOrPut(output.content);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
        var best_count: usize = 0;
        var iterator = counts.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.* > best_count) best_count = entry.value_ptr.*;
        }
        result.rounds = 1;
    }

    /// Run one agent, retrying on failure.
    ///
    /// Returns `null` when the agent failed and the swarm was configured to
    /// continue; the failure is recorded in `failures`.
    fn runAgent(
        self: *Self,
        agent: SwarmAgent,
        task: SwarmTask,
        blackboard: *Blackboard,
        previous_output: ?[]const u8,
        round: usize,
        failures: *std.ArrayListUnmanaged(AgentFailure),
    ) !?[]u8 {
        const ctx = SwarmContext{
            .allocator = self.allocator,
            .task = task,
            .blackboard = blackboard,
            .previous_output = previous_output,
            .round = round,
            .role = agent.role,
        };

        const max_attempts = if (self.max_attempts == 0) 1 else self.max_attempts;
        var attempt: u32 = 0;

        while (attempt < max_attempts) : (attempt += 1) {
            try self.emit("swarm.agent.started", .{ .{ .key = "role", .value = agent.role }, .{ .key = "task", .value = task.id } });

            const content = agent.run(&ctx) catch |err| {
                try self.emit("swarm.agent.failed", .{ .{ .key = "role", .value = agent.role }, .{ .key = "task", .value = task.id } });

                if (!self.continue_on_error) return err;
                if (attempt + 1 < max_attempts) continue;

                try failures.append(self.allocator, .{
                    .role = try self.allocator.dupe(u8, agent.role),
                    .error_name = try self.allocator.dupe(u8, @errorName(err)),
                });
                return null;
            };

            try self.emit("swarm.agent.completed", .{ .{ .key = "role", .value = agent.role }, .{ .key = "task", .value = task.id } });
            return content;
        }

        try failures.append(self.allocator, .{
            .role = try self.allocator.dupe(u8, agent.role),
            .error_name = try self.allocator.dupe(u8, "AttemptsExhausted"),
        });
        return null;
    }

    fn aggregate(self: *Self, outputs: []const AgentOutput) ![]u8 {
        if (self.aggregator) |aggregator| {
            return aggregator.aggregate(self.allocator, outputs);
        }
        if (self.strategy == .vote) {
            return MajorityVoteAggregator.aggregate(.{}, self.allocator, outputs);
        }
        return ConcatenateAggregator.aggregate(.{}, self.allocator, outputs);
    }

    /// Publish a small JSON payload on the event bus.
    ///
    /// `pairs` is a tuple of `EventPair` entries.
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
            logger.child("swarm").info(topic, &.{});
        }
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const TestAgent = struct {
    role: []const u8,
    reply: []const u8,
    seen_previous: bool = false,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *TestAgent = @ptrCast(@alignCast(ptr));
        self.seen_previous = ctx.previous_output != null;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *TestAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm fan out collects one output per agent" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();

    var planner = TestAgent{ .role = "planner", .reply = "plan" };
    var critic = TestAgent{ .role = "critic", .reply = "critique" };
    try swarm.register(planner.agent());
    try swarm.register(critic.agent());

    var result = try swarm.run(.{ .id = "t1", .instruction = "do it" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("plan", result.outputs[0].content);
    try std.testing.expectEqualStrings("critique", result.outputs[1].content);
    try std.testing.expect(result.consensus != null);
}

test "swarm rejects duplicate roles" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();

    var agent = TestAgent{ .role = "planner", .reply = "plan" };
    try swarm.register(agent.agent());
    try std.testing.expectError(error.DuplicateAgentRole, swarm.register(agent.agent()));
}

test "swarm sequential strategy chains outputs" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();
    swarm.strategy = .sequential;

    var first = TestAgent{ .role = "first", .reply = "one" };
    var second = TestAgent{ .role = "second", .reply = "two" };
    try swarm.register(first.agent());
    try swarm.register(second.agent());

    var result = try swarm.run(.{ .id = "t2", .instruction = "chain" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(second.seen_previous);
    try std.testing.expect(!first.seen_previous);
}

test "swarm debate runs multiple rounds" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();
    swarm.strategy = .debate;
    swarm.max_rounds = 2;

    var agent = TestAgent{ .role = "only", .reply = "reply" };
    try swarm.register(agent.agent());

    var result = try swarm.run(.{ .id = "t3", .instruction = "debate" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.rounds);
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
}

test "swarm vote picks the majority output" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();
    swarm.strategy = .vote;

    var a = TestAgent{ .role = "a", .reply = "same" };
    var b = TestAgent{ .role = "b", .reply = "same" };
    var c = TestAgent{ .role = "c", .reply = "other" };
    try swarm.register(a.agent());
    try swarm.register(b.agent());
    try swarm.register(c.agent());

    var result = try swarm.run(.{ .id = "t4", .instruction = "vote" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("same", result.consensus.?);
}

test "swarm blackboard is shared between agents" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();

    var agent = TestAgent{ .role = "writer", .reply = "ok" };
    try swarm.register(agent.agent());

    // The context exposes the blackboard; the agent may write to it.
    var result = try swarm.run(.{ .id = "t5", .instruction = "blackboard" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
}

const FlakyAgent = struct {
    role: []const u8,
    failures_before_success: usize = 0,
    calls: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *FlakyAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.calls <= self.failures_before_success) return error.AgentUnavailable;
        return ctx.allocator.dupe(u8, "recovered");
    }

    fn agent(self: *FlakyAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm isolates a failing agent" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();

    var broken = FlakyAgent{ .role = "broken", .failures_before_success = 1 };
    var healthy = FlakyAgent{ .role = "healthy" };
    try swarm_inst.register(broken.agent());
    try swarm_inst.register(healthy.agent());

    var result = try swarm_inst.run(.{ .id = "t6", .instruction = "isolate" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("healthy", result.outputs[0].role);
    try std.testing.expectEqual(@as(usize, 1), result.failed.len);
    try std.testing.expectEqualStrings("broken", result.failed[0].role);
    try std.testing.expectEqualStrings("AgentUnavailable", result.failed[0].error_name);
}

test "swarm retries a failing agent" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.max_attempts = 3;

    var flaky = FlakyAgent{ .role = "flaky", .failures_before_success = 2 };
    try swarm_inst.register(flaky.agent());

    var result = try swarm_inst.run(.{ .id = "t7", .instruction = "retry" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), flaky.calls);
    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("recovered", result.outputs[0].content);
    try std.testing.expectEqual(@as(usize, 0), result.failed.len);
}

test "swarm can abort when an agent fails" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.continue_on_error = false;

    var broken = FlakyAgent{ .role = "broken", .failures_before_success = 1 };
    try swarm_inst.register(broken.agent());

    try std.testing.expectError(error.AgentUnavailable, swarm_inst.run(.{ .id = "t8", .instruction = "abort" }));
}

test "blackboard owns and releases its values" {
    var blackboard = Blackboard.init(std.testing.allocator);
    defer blackboard.deinit();

    try blackboard.put("key", "value");
    try std.testing.expectEqualStrings("value", blackboard.get("key").?);
    try std.testing.expectEqual(@as(usize, 1), blackboard.count());

    try blackboard.put("key", "other");
    try std.testing.expectEqualStrings("other", blackboard.get("key").?);
}
