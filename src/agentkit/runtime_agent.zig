//! Adapter that lets an agent runtime act as a swarm agent.
//!
//! The adapter connects the two substrates of the module: a `Swarm` decides
//! *who* works on a task, an `AgentRuntime` decides *how* one agent works.
//! Prompt assembly stays in the product layer — the adapter only executes the
//! messages it is handed.

const std = @import("std");
const llm = @import("llm_provider.zig");
const runtime_mod = @import("runtime.zig");
const swarm = @import("swarm.zig");

/// Builds the conversation for one swarm task.
///
/// Provide `build` (task only) or `build_with_context` (full `SwarmContext`:
/// `previous_output`, `round`, `role` and the shared blackboard). When both are
/// set, `build_with_context` wins. The returned slice is owned by the caller:
/// the adapter releases the messages (and their string content) once the run
/// finished.
pub const MessageBuilder = struct {
    ctx: ?*anyopaque = null,
    build: ?*const fn (ctx: ?*anyopaque, task: swarm.SwarmTask, allocator: std.mem.Allocator) anyerror![]runtime_mod.Message = null,
    build_with_context: ?*const fn (ctx: ?*anyopaque, swarm_ctx: *const swarm.SwarmContext, allocator: std.mem.Allocator) anyerror![]runtime_mod.Message = null,
};

/// A swarm agent backed by an agent runtime.
pub const RuntimeAgent = struct {
    allocator: std.mem.Allocator,
    agent_runtime: *runtime_mod.AgentRuntime,
    builder: MessageBuilder,
    model: []const u8,
    /// Role the agent is registered under.
    role: []const u8 = "agent",
    /// Tool schemas handed to the provider.
    tools: ?[]const llm.ToolSchema = null,

    const Self = @This();

    pub fn init(
        allocator: std.mem.Allocator,
        agent_runtime: *runtime_mod.AgentRuntime,
        builder: MessageBuilder,
        model: []const u8,
        role: []const u8,
    ) Self {
        return .{
            .allocator = allocator,
            .agent_runtime = agent_runtime,
            .builder = builder,
            .model = model,
            .role = role,
        };
    }

    /// Expose the agent through the swarm agent interface.
    pub fn asSwarmAgent(self: *Self) swarm.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }

    fn run(ptr: *anyopaque, ctx: *const swarm.SwarmContext) anyerror![]u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const messages = blk: {
            if (self.builder.build_with_context) |build_context| {
                break :blk try build_context(self.builder.ctx, ctx, self.allocator);
            }
            if (self.builder.build) |build| {
                break :blk try build(self.builder.ctx, ctx.task, self.allocator);
            }
            return error.MessageBuilderMissing;
        };
        defer {
            for (messages) |message| {
                if (message.content) |content| self.allocator.free(content);
            }
            self.allocator.free(messages);
        }

        var result = try self.agent_runtime.run(.{
            .model = self.model,
            .messages = messages,
            .tools = self.tools,
        });
        defer result.deinit(self.allocator);

        // Report provider usage to the swarm's shared token budget (no-op
        // when the context has no budget).
        ctx.chargeTokens(result.usage.total());

        const content = result.content orelse return self.allocator.dupe(u8, "");
        return self.allocator.dupe(u8, content);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const MockProvider = struct {
    allocator: std.mem.Allocator,
    answer: []const u8 = "runtime answer",
    usage: llm.TokenUsage = .{},

    fn complete(ptr: *anyopaque, request: llm.CompletionRequest) llm.ProviderError!llm.CompletionResponse {
        const self: *MockProvider = @ptrCast(@alignCast(ptr));
        _ = request;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        return .{
            .content = try arena.allocator().dupe(u8, self.answer),
            .usage = self.usage,
            .arena = arena,
        };
    }

    fn completeStream(ptr: *anyopaque, request: llm.CompletionRequest, callback: llm.StreamCallback) llm.ProviderError!llm.CompletionResponse {
        _ = callback;
        return complete(ptr, request);
    }

    fn name(_: *anyopaque) []const u8 {
        return "mock";
    }

    fn deinit(_: *anyopaque) void {}

    fn asProvider(self: *MockProvider) llm.LlmProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &.{
            .complete = complete,
            .completeStream = completeStream,
            .name = name,
            .deinit = deinit,
        } };
    }
};

fn buildMessages(ctx: ?*anyopaque, task: swarm.SwarmTask, allocator: std.mem.Allocator) anyerror![]runtime_mod.Message {
    _ = ctx;
    const messages = try allocator.alloc(runtime_mod.Message, 1);
    messages[0] = .{
        .role = .user,
        .content = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ task.id, task.instruction }),
    };
    return messages;
}

test "runtime agent answers a swarm task" {
    var provider = MockProvider{ .allocator = std.testing.allocator };
    var runtime = runtime_mod.AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});

    var agent = RuntimeAgent.init(
        std.testing.allocator,
        &runtime,
        .{ .ctx = null, .build = buildMessages },
        "test-model",
        "planner",
    );

    var swarm_inst = swarm.Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    try swarm_inst.register(agent.asSwarmAgent());

    var result = try swarm_inst.run(.{ .id = "t1", .instruction = "plan the work" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("planner", result.outputs[0].role);
    try std.testing.expectEqualStrings("runtime answer", result.outputs[0].content);
}

test "runtime agent reports an empty answer when the provider stays silent" {
    var provider = MockProvider{ .allocator = std.testing.allocator, .answer = "" };
    var runtime = runtime_mod.AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});

    var agent = RuntimeAgent.init(
        std.testing.allocator,
        &runtime,
        .{ .ctx = null, .build = buildMessages },
        "test-model",
        "planner",
    );

    var swarm_inst = swarm.Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    try swarm_inst.register(agent.asSwarmAgent());

    var result = try swarm_inst.run(.{ .id = "t2", .instruction = "stay silent" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("", result.outputs[0].content);
}

const EchoMessagesProvider = struct {
    allocator: std.mem.Allocator,

    fn complete(ptr: *anyopaque, request: llm.CompletionRequest) llm.ProviderError!llm.CompletionResponse {
        const self: *EchoMessagesProvider = @ptrCast(@alignCast(ptr));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        var content: []const u8 = "";
        if (request.messages.len > 0) {
            content = try arena.allocator().dupe(u8, request.messages[request.messages.len - 1].content orelse "");
        }
        return .{
            .content = content,
            .usage = .{},
            .arena = arena,
        };
    }

    fn completeStream(ptr: *anyopaque, request: llm.CompletionRequest, callback: llm.StreamCallback) llm.ProviderError!llm.CompletionResponse {
        _ = callback;
        return complete(ptr, request);
    }

    fn name(_: *anyopaque) []const u8 {
        return "echo-messages";
    }

    fn deinit(_: *anyopaque) void {}

    fn asProvider(self: *EchoMessagesProvider) llm.LlmProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &.{
            .complete = complete,
            .completeStream = completeStream,
            .name = name,
            .deinit = deinit,
        } };
    }
};

fn buildWithContext(_: ?*anyopaque, swarm_ctx: *const swarm.SwarmContext, allocator: std.mem.Allocator) anyerror![]runtime_mod.Message {
    const messages = try allocator.alloc(runtime_mod.Message, 1);
    errdefer allocator.free(messages);
    const content = if (swarm_ctx.previous_output) |previous|
        try std.fmt.allocPrint(allocator, "{s} -> {s}", .{ previous, swarm_ctx.task.instruction })
    else
        try std.fmt.allocPrint(allocator, "{s} [{s}]", .{ swarm_ctx.task.instruction, swarm_ctx.role });
    messages[0] = .{ .role = .user, .content = content };
    return messages;
}

test "runtime agent chains previous output through a context-aware builder" {
    var provider = EchoMessagesProvider{ .allocator = std.testing.allocator };
    var runtime = runtime_mod.AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});

    var planner = RuntimeAgent.init(
        std.testing.allocator,
        &runtime,
        .{ .build_with_context = buildWithContext },
        "test-model",
        "planner",
    );
    var writer = RuntimeAgent.init(
        std.testing.allocator,
        &runtime,
        .{ .build_with_context = buildWithContext },
        "test-model",
        "writer",
    );

    var swarm_inst = swarm.Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;
    try swarm_inst.register(planner.asSwarmAgent());
    try swarm_inst.register(writer.asSwarmAgent());

    var result = try swarm_inst.run(.{ .id = "t_chain", .instruction = "plan the work" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("plan the work [planner]", result.outputs[0].content);
    try std.testing.expectEqualStrings("plan the work [planner] -> plan the work", result.outputs[1].content);
}

test "runtime agent reports a missing message builder" {
    var provider = MockProvider{ .allocator = std.testing.allocator };
    var runtime = runtime_mod.AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});

    var agent = RuntimeAgent.init(std.testing.allocator, &runtime, .{}, "test-model", "planner");
    var swarm_inst = swarm.Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.continue_on_error = false;
    try swarm_inst.register(agent.asSwarmAgent());

    try std.testing.expectError(error.MessageBuilderMissing, swarm_inst.run(.{ .id = "t_missing", .instruction = "nothing" }));
}

test "runtime agent reports provider usage to the swarm token budget" {
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .answer = "ok",
        .usage = .{ .prompt_tokens = 3, .completion_tokens = 4 },
    };
    var runtime = runtime_mod.AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});

    var a = RuntimeAgent.init(std.testing.allocator, &runtime, .{ .build = buildMessages }, "test-model", "a");
    var b = RuntimeAgent.init(std.testing.allocator, &runtime, .{ .build = buildMessages }, "test-model", "b");
    var c = RuntimeAgent.init(std.testing.allocator, &runtime, .{ .build = buildMessages }, "test-model", "c");

    var swarm_inst = swarm.Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;
    swarm_inst.token_budget = 10;
    try swarm_inst.register(a.asSwarmAgent());
    try swarm_inst.register(b.asSwarmAgent());
    try swarm_inst.register(c.asSwarmAgent());

    var result = try swarm_inst.run(.{ .id = "t_budget", .instruction = "plan" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.budget_exhausted);
    try std.testing.expectEqual(@as(u64, 14), result.tokens_used);
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
}
