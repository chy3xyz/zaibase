//! Agent Runtime — generic agent execution loop.
//!
//! The runtime tracks context usage against the configured ContextWindow and
//! fires the on_compress callback when the usage ratio reaches the threshold;
//! it never compresses on its own — the product layer decides what to drop.
const std = @import("std");
const llm = @import("llm_provider.zig");
const context_policy = @import("context_policy.zig");
const tool_exposure_mod = @import("tool_exposure.zig");

pub const Message = llm.Message;
pub const ToolCall = llm.ToolCall;
pub const ContextCompaction = context_policy.ContextCompaction;
pub const ToolExposure = tool_exposure_mod.ToolExposure;

pub const IterationBudget = struct {
    max_iterations: u32 = 90,
    current: u32 = 0,

    pub fn exhausted(self: IterationBudget) bool {
        return self.current >= self.max_iterations;
    }

    pub fn tick(self: *IterationBudget) void {
        self.current += 1;
    }

    pub fn remaining(self: IterationBudget) u32 {
        if (self.current >= self.max_iterations) return 0;
        return self.max_iterations - self.current;
    }
};

pub const ContextWindow = struct {
    max_tokens: u32,
    used_tokens: u32 = 0,
    compression_threshold: f32 = 0.5,

    pub fn usageRatio(self: ContextWindow) f32 {
        if (self.max_tokens == 0) return 0;
        return @as(f32, @floatFromInt(self.used_tokens)) / @as(f32, @floatFromInt(self.max_tokens));
    }

    pub fn needsCompression(self: ContextWindow) bool {
        return self.usageRatio() >= self.compression_threshold;
    }
};

pub const CallbackSurface = struct {
    ctx: ?*anyopaque = null,
    on_tool_progress: ?*const fn (ctx: *anyopaque, tool_name: []const u8, started: bool) void = null,
    on_thinking: ?*const fn (ctx: *anyopaque, thinking: bool) void = null,
    on_stream_delta: ?*const fn (ctx: *anyopaque, content: []const u8, done: bool) void = null,
    on_step: ?*const fn (ctx: *anyopaque, iteration: u32) void = null,
    /// Called when context usage reaches the compression threshold.
    /// The runtime never compresses by itself; the product layer decides
    /// what to drop or summarize before the next iteration.
    on_compress: ?*const fn (ctx: *anyopaque) void = null,

    pub fn toolProgress(self: CallbackSurface, tool_name: []const u8, started: bool) void {
        if (self.on_tool_progress) |cb| if (self.ctx) |c| cb(c, tool_name, started);
    }
    pub fn thinking(self: CallbackSurface, is_thinking: bool) void {
        if (self.on_thinking) |cb| if (self.ctx) |c| cb(c, is_thinking);
    }
    pub fn streamDelta(self: CallbackSurface, content: []const u8, done: bool) void {
        if (self.on_stream_delta) |cb| if (self.ctx) |c| cb(c, content, done);
    }
    pub fn step(self: CallbackSurface, iteration: u32) void {
        if (self.on_step) |cb| if (self.ctx) |c| cb(c, iteration);
    }
    pub fn compress(self: CallbackSurface) void {
        if (self.on_compress) |cb| if (self.ctx) |c| cb(c);
    }
};

pub const FallbackChain = struct {
    providers: []const llm.LlmProvider,
    current_index: usize = 0,

    pub fn current(self: FallbackChain) ?llm.LlmProvider {
        if (self.providers.len == 0) return null;
        return self.providers[self.current_index];
    }
    pub fn advance(self: *FallbackChain) bool {
        if (self.current_index + 1 < self.providers.len) {
            self.current_index += 1;
            return true;
        }
        return false;
    }
    pub fn reset(self: *FallbackChain) void {
        self.current_index = 0;
    }
};

/// Errors an agent run may report.
pub const AgentRunError = error{
    /// Every provider in the chain failed (or the only provider failed).
    ProviderRequestFailed,
    /// A provider requested a tool call but no tool executor is configured.
    ToolExecutorMissing,
    /// The configured tool executor failed a tool call.
    ToolExecutionFailed,
} || std.mem.Allocator.Error;

/// Errors a tool executor may report.
pub const ToolExecutionError = error{
    /// The executor rejected the call (e.g. unknown or invalid arguments).
    ToolExecutionRejected,
} || std.mem.Allocator.Error;

pub const ToolExecutor = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        execute: *const fn (ptr: *anyopaque, tool_name: []const u8, arguments: []const u8) ToolExecutionError![]const u8,
    };

    pub fn execute(self: ToolExecutor, tool_name: []const u8, arguments: []const u8) ToolExecutionError![]const u8 {
        return self.vtable.execute(self.ptr, tool_name, arguments);
    }
};

pub const TurnResult = enum { text_response, tool_calls_pending, budget_exhausted, provider_error };

pub const RuntimeConfig = struct {
    budget: IterationBudget = .{},
    context_window: ContextWindow = .{ .max_tokens = 200_000 },
    callbacks: CallbackSurface = .{},
    stream: bool = false,
    /// Opt-in context compaction: truncates oversized tool results and trims
    /// old history when the context window reaches its threshold. Disabled by
    /// default (the runtime only fires `on_compress` then).
    compaction: ContextCompaction = .{},
    /// Opt-in progressive tool exposure: only direct tools plus the discovery
    /// meta-tool are sent to the provider; deferred tools are activated on
    /// demand. Disabled by default (all tools are sent every call).
    tool_exposure: ToolExposure = .{},
};

/// Why an agent run stopped.
pub const AgentStopReason = enum {
    /// The provider returned a final answer.
    completed,
    /// The iteration budget was exhausted.
    budget_exhausted,
    /// Every provider failed.
    provider_error,
    /// A tool call failed.
    tool_failed,

    pub fn asText(self: AgentStopReason) []const u8 {
        return switch (self) {
            .completed => "completed",
            .budget_exhausted => "budget_exhausted",
            .provider_error => "provider_error",
            .tool_failed => "tool_failed",
        };
    }
};

/// One tool invocation performed by the agent.
pub const AgentToolInvocation = struct {
    tool_name: []u8,
    arguments: []u8,
    result_json: []u8,

    pub fn deinit(self: *AgentToolInvocation, allocator: std.mem.Allocator) void {
        allocator.free(self.tool_name);
        allocator.free(self.arguments);
        allocator.free(self.result_json);
    }
};

/// Input of an agent run.
///
/// The runtime never assembles prompts: messages and tool schemas are supplied
/// by the caller, prompt assembly stays in the product layer.
pub const AgentRunRequest = struct {
    model: []const u8,
    messages: []const Message,
    tools: ?[]const llm.ToolSchema = null,
    temperature: f32 = 0.7,
    max_tokens: ?u32 = null,
};

/// Result of an agent run.
pub const AgentRunResult = struct {
    /// Final answer of the agent.
    content: ?[]u8 = null,
    /// Number of provider iterations that were executed.
    iterations: u32 = 0,
    usage: llm.TokenUsage = .{},
    stop_reason: AgentStopReason = .completed,
    /// Tool calls that were performed, in order.
    tool_invocations: []AgentToolInvocation = &.{},
    /// Number of context compaction actions applied during the run
    /// (truncated tool results and/or trimmed histories).
    compactions: u32 = 0,

    pub fn deinit(self: *AgentRunResult, allocator: std.mem.Allocator) void {
        for (self.tool_invocations) |*invocation| invocation.deinit(allocator);
        allocator.free(self.tool_invocations);
        if (self.content) |content| allocator.free(content);
    }
};

/// What one iteration of an agent run produced.
const StepOutcome = enum {
    /// Another iteration is needed (tool calls were executed).
    retry,
    /// The agent produced its final answer.
    done,
};

/// Bridges the provider stream callback onto the runtime CallbackSurface.
const StreamBridge = struct {
    callbacks: CallbackSurface,

    fn onDelta(ctx: *anyopaque, content: []const u8, done: bool) void {
        const self: *StreamBridge = @ptrCast(@alignCast(ctx));
        self.callbacks.streamDelta(content, done);
    }
};

pub const AgentRuntime = struct {
    allocator: std.mem.Allocator,
    provider: llm.LlmProvider,
    tool_executor: ?ToolExecutor = null,
    /// Providers to try, in order, after the primary provider failed.
    fallback: ?FallbackChain = null,
    config: RuntimeConfig,
    /// Whether the fallback chain was already used for this run.
    fallback_used: bool = false,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, provider: llm.LlmProvider, config: RuntimeConfig) AgentRuntime {
        return .{ .allocator = allocator, .provider = provider, .tool_executor = null, .config = config };
    }

    pub fn setToolExecutor(self: *AgentRuntime, executor: ToolExecutor) void {
        self.tool_executor = executor;
    }

    /// Set the providers that are tried, in order, when the primary provider fails.
    pub fn setFallback(self: *AgentRuntime, chain: FallbackChain) void {
        self.fallback = chain;
        self.fallback_used = false;
    }

    /// Run the agent until it answers, the budget runs out or a provider fails.
    pub fn run(self: *AgentRuntime, request: AgentRunRequest) AgentRunError!AgentRunResult {
        var result = AgentRunResult{};
        errdefer result.deinit(self.allocator);

        var history: std.ArrayListUnmanaged(Message) = .empty;
        defer history.deinit(self.allocator);

        var owned_strings: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (owned_strings.items) |item| self.allocator.free(item);
            owned_strings.deinit(self.allocator);
        }

        var owned_calls: std.ArrayListUnmanaged([]llm.ToolCall) = .empty;
        defer {
            for (owned_calls.items) |item| self.allocator.free(item);
            owned_calls.deinit(self.allocator);
        }

        var invocations: std.ArrayListUnmanaged(AgentToolInvocation) = .empty;
        errdefer {
            for (invocations.items) |*invocation| invocation.deinit(self.allocator);
            invocations.deinit(self.allocator);
        }

        for (request.messages) |message| {
            try history.append(self.allocator, message);
        }

        var exposure: ?tool_exposure_mod.ExposureState = null;
        defer if (exposure) |*state| state.deinit();
        if (self.config.tool_exposure.enabled) {
            if (request.tools) |tools| {
                if (tools.len > 0) {
                    exposure = try tool_exposure_mod.ExposureState.init(self.allocator, tools, self.config.tool_exposure);
                }
            }
        }

        while (true) {
            if (self.config.budget.exhausted()) {
                result.stop_reason = .budget_exhausted;
                break;
            }

            self.config.budget.tick();
            result.iterations += 1;
            self.config.callbacks.step(result.iterations);

            const outcome = try self.runIteration(
                request,
                &history,
                &owned_strings,
                &owned_calls,
                &invocations,
                &result,
                if (exposure) |*state| state else null,
            );

            if (outcome == .done) break;
        }

        result.tool_invocations = try invocations.toOwnedSlice(self.allocator);
        return result;
    }

    /// Execute one provider iteration.
    fn runIteration(
        self: *AgentRuntime,
        request: AgentRunRequest,
        history: *std.ArrayListUnmanaged(Message),
        owned_strings: *std.ArrayListUnmanaged([]u8),
        owned_calls: *std.ArrayListUnmanaged([]llm.ToolCall),
        invocations: *std.ArrayListUnmanaged(AgentToolInvocation),
        result: *AgentRunResult,
        exposure: ?*tool_exposure_mod.ExposureState,
    ) AgentRunError!StepOutcome {
        var stream_bridge = StreamBridge{ .callbacks = self.config.callbacks };
        const tools_for_call: ?[]const llm.ToolSchema = if (exposure) |state| state.tools() else request.tools;
        var response = self.callProvider(.{
            .model = request.model,
            .messages = history.items,
            .tools = tools_for_call,
            .temperature = request.temperature,
            .max_tokens = request.max_tokens,
            .stream = self.config.stream,
        }, &stream_bridge) catch {
            if (self.nextFallback()) |fallback_provider| {
                self.provider = fallback_provider;
                return .retry;
            }
            result.stop_reason = .provider_error;
            return error.ProviderRequestFailed;
        };
        defer response.deinit();

        result.usage.prompt_tokens += response.usage.prompt_tokens;
        result.usage.completion_tokens += response.usage.completion_tokens;

        // The context window tracks the prompt size: one estimate of the
        // full history per iteration, so the product layer sees the growth
        // of the conversation, not just the completions.
        self.config.context_window.used_tokens = ContextCompaction.estimateTokens(history.items);
        if (self.config.context_window.needsCompression()) {
            if (self.config.compaction.compactHistory(history, self.config.context_window.max_tokens)) {
                result.compactions += 1;
                self.config.context_window.used_tokens = ContextCompaction.estimateTokens(history.items);
            }
            self.config.callbacks.compress();
        }

        const calls = response.tool_calls orelse &[_]llm.ToolCall{};
        if (calls.len == 0) {
            if (response.content) |text| {
                result.content = try self.allocator.dupe(u8, text);
            }
            result.stop_reason = .completed;
            return .done;
        }

        const assistant = try self.ownAssistantMessage(response, owned_strings, owned_calls);
        try history.append(self.allocator, assistant);

        for (calls) |call| {
            self.config.callbacks.toolProgress(call.name, true);

            const search_state: ?*tool_exposure_mod.ExposureState = if (exposure) |state| blk: {
                if (state.isSearchCall(call.name)) break :blk state;
                break :blk null;
            } else null;

            var raw_output: []u8 = undefined;
            var invocation_output: []const u8 = undefined;
            if (search_state) |state| {
                raw_output = state.handleSearch(self.allocator, call.arguments) catch |err| {
                    self.config.callbacks.toolProgress(call.name, false);
                    return err;
                };
                invocation_output = raw_output;
            } else {
                const executor = self.tool_executor orelse {
                    self.config.callbacks.toolProgress(call.name, false);
                    result.stop_reason = .tool_failed;
                    return error.ToolExecutorMissing;
                };
                const output = executor.execute(call.name, call.arguments) catch {
                    self.config.callbacks.toolProgress(call.name, false);
                    result.stop_reason = .tool_failed;
                    return error.ToolExecutionFailed;
                };
                raw_output = self.allocator.dupe(u8, output) catch |err| {
                    self.config.callbacks.toolProgress(call.name, false);
                    return err;
                };
                invocation_output = output;
            }
            self.config.callbacks.toolProgress(call.name, false);

            // Large tool results are truncated in the model-visible history;
            // the full result stays available in `tool_invocations`.
            var history_content: []const u8 = raw_output;
            var truncated_output: ?[]u8 = null;
            if (self.config.compaction.enabled and self.config.compaction.max_tool_result_bytes > 0 and
                search_state == null and !self.config.compaction.protects(call.name))
            {
                truncated_output = ContextCompaction.truncateText(
                    self.allocator,
                    raw_output,
                    self.config.compaction.max_tool_result_bytes,
                    self.config.compaction.truncation_marker,
                ) catch |err| {
                    self.allocator.free(raw_output);
                    return err;
                };
                if (truncated_output) |truncated| {
                    history_content = truncated;
                    result.compactions += 1;
                    self.allocator.free(raw_output);
                }
            }
            if (truncated_output) |truncated| {
                owned_strings.append(self.allocator, truncated) catch |err| {
                    self.allocator.free(truncated);
                    return err;
                };
            } else {
                owned_strings.append(self.allocator, raw_output) catch |err| {
                    self.allocator.free(raw_output);
                    return err;
                };
            }

            const call_id = try self.allocator.dupe(u8, call.id);
            owned_strings.append(self.allocator, call_id) catch |err| {
                self.allocator.free(call_id);
                return err;
            };

            try history.append(self.allocator, .{
                .role = .tool,
                .content = history_content,
                .tool_call_id = call_id,
            });

            try invocations.append(self.allocator, .{
                .tool_name = try self.allocator.dupe(u8, call.name),
                .arguments = try self.allocator.dupe(u8, call.arguments),
                .result_json = try self.allocator.dupe(u8, invocation_output),
            });
        }

        return .retry;
    }

    /// Copy the assistant turn (content + tool calls) into owned storage.
    fn ownAssistantMessage(
        self: *AgentRuntime,
        response: llm.CompletionResponse,
        owned_strings: *std.ArrayListUnmanaged([]u8),
        owned_calls: *std.ArrayListUnmanaged([]llm.ToolCall),
    ) !Message {
        var message = Message{ .role = .assistant };

        if (response.content) |content| {
            const dup = try self.allocator.dupe(u8, content);
            try owned_strings.append(self.allocator, dup);
            message.content = dup;
        }

        if (response.tool_calls) |calls| {
            if (calls.len > 0) {
                const dup_calls = try self.allocator.alloc(llm.ToolCall, calls.len);
                for (calls, 0..) |call, index| {
                    const id = try self.allocator.dupe(u8, call.id);
                    try owned_strings.append(self.allocator, id);
                    const name = try self.allocator.dupe(u8, call.name);
                    try owned_strings.append(self.allocator, name);
                    const arguments = try self.allocator.dupe(u8, call.arguments);
                    try owned_strings.append(self.allocator, arguments);
                    dup_calls[index] = .{ .id = id, .name = name, .arguments = arguments };
                }
                try owned_calls.append(self.allocator, dup_calls);
                message.tool_calls = dup_calls;
            }
        }

        return message;
    }

    /// Call the active provider, streaming deltas through `bridge` when
    /// `config.stream` is enabled.
    fn callProvider(self: *AgentRuntime, request: llm.CompletionRequest, bridge: *StreamBridge) llm.ProviderError!llm.CompletionResponse {
        if (self.config.stream) {
            return self.provider.completeStream(request, .{
                .ctx = @ptrCast(bridge),
                .on_delta = StreamBridge.onDelta,
            });
        }
        return self.provider.complete(request);
    }

    /// Next provider of the fallback chain, if any.
    fn nextFallback(self: *AgentRuntime) ?llm.LlmProvider {
        if (self.fallback) |*chain| {
            if (!self.fallback_used) {
                self.fallback_used = true;
                if (chain.current()) |provider| return provider;
            }
            if (chain.advance()) {
                return chain.current();
            }
        }
        return null;
    }
};

test "IterationBudget lifecycle" {
    var budget = IterationBudget{ .max_iterations = 3 };
    try std.testing.expect(!budget.exhausted());
    budget.tick();
    budget.tick();
    budget.tick();
    try std.testing.expect(budget.exhausted());
    try std.testing.expectEqual(@as(u32, 0), budget.remaining());
}

test "ContextWindow compression trigger" {
    const cw = ContextWindow{ .max_tokens = 1000, .used_tokens = 600 };
    try std.testing.expect(cw.needsCompression());
    const cw2 = ContextWindow{ .max_tokens = 1000, .used_tokens = 400 };
    try std.testing.expect(!cw2.needsCompression());
}

test "CallbackSurface no-op when null" {
    const cb = CallbackSurface{};
    cb.toolProgress("test", true);
    cb.thinking(true);
    cb.streamDelta("hello", false);
    cb.step(1);
}

// ── Tests ────────────────────────────────────────────────────────────────────

const MockResponse = struct {
    content: ?[]const u8 = null,
    tool_calls: []const llm.ToolCall = &.{},
};

const MockProvider = struct {
    allocator: std.mem.Allocator,
    responses: []const MockResponse,
    index: usize = 0,
    fail: bool = false,
    seen_messages: usize = 0,
    max_seen_messages: usize = 0,
    seen_stream: bool = false,
    call_count: usize = 0,
    tool_counts: [16]usize = [_]usize{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    last_tool_message_len: usize = 0,
    saw_system_first: bool = false,

    fn complete(ptr: *anyopaque, request: llm.CompletionRequest) llm.ProviderError!llm.CompletionResponse {
        const self: *MockProvider = @ptrCast(@alignCast(ptr));
        if (self.fail) return error.ProviderFailure;

        self.seen_messages = request.messages.len;
        if (self.seen_messages > self.max_seen_messages) self.max_seen_messages = self.seen_messages;
        self.seen_stream = request.stream;
        if (self.call_count < self.tool_counts.len) {
            self.tool_counts[self.call_count] = if (request.tools) |tools| tools.len else 0;
        }
        self.call_count += 1;
        if (request.messages.len > 0) {
            const last = request.messages[request.messages.len - 1];
            if (last.role == .tool) {
                self.last_tool_message_len = if (last.content) |content| content.len else 0;
            }
            self.saw_system_first = request.messages[0].role == .system;
        }
        const scripted = self.responses[@min(self.index, self.responses.len - 1)];
        self.index += 1;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const content: ?[]const u8 = if (scripted.content) |text|
            try arena.allocator().dupe(u8, text)
        else
            null;

        var calls: ?[]llm.ToolCall = null;
        if (scripted.tool_calls.len > 0) {
            const owned = try arena.allocator().alloc(llm.ToolCall, scripted.tool_calls.len);
            for (scripted.tool_calls, 0..) |call, index| {
                owned[index] = .{
                    .id = try arena.allocator().dupe(u8, call.id),
                    .name = try arena.allocator().dupe(u8, call.name),
                    .arguments = try arena.allocator().dupe(u8, call.arguments),
                };
            }
            calls = owned;
        }

        return .{
            .content = content,
            .tool_calls = calls,
            .usage = .{ .prompt_tokens = 3, .completion_tokens = 5 },
            .arena = arena,
        };
    }

    fn completeStream(ptr: *anyopaque, request: llm.CompletionRequest, callback: llm.StreamCallback) llm.ProviderError!llm.CompletionResponse {
        var response = try complete(ptr, request);
        errdefer response.deinit();
        if (response.content) |text| callback.on_delta(callback.ctx, text, false);
        callback.on_delta(callback.ctx, "", true);
        return response;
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

const MockTool = struct {
    calls: usize = 0,
    result: []const u8 = "{\"ok\":true}",

    fn execute(ptr: *anyopaque, tool_name: []const u8, arguments: []const u8) ToolExecutionError![]const u8 {
        const self: *MockTool = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        _ = tool_name;
        _ = arguments;
        return self.result;
    }

    fn asExecutor(self: *MockTool) ToolExecutor {
        return .{ .ptr = @ptrCast(self), .vtable = &.{ .execute = execute } };
    }
};

test "agent runtime returns the provider answer" {
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{.{ .content = "final answer" }},
    };

    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});
    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "hello" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("final answer", result.content.?);
    try std.testing.expectEqual(@as(u32, 1), result.iterations);
    try std.testing.expectEqual(AgentStopReason.completed, result.stop_reason);
    try std.testing.expectEqual(@as(u32, 3), result.usage.prompt_tokens);
}

test "agent runtime executes tool calls and continues" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{
            .{ .tool_calls = &calls },
            .{ .content = "done" },
        },
    };
    var tool = MockTool{};

    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});
    runtime.setToolExecutor(tool.asExecutor());

    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "use a tool" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), tool.calls);
    try std.testing.expectEqual(@as(u32, 2), result.iterations);
    try std.testing.expectEqualStrings("done", result.content.?);
    try std.testing.expectEqual(@as(usize, 1), result.tool_invocations.len);
    try std.testing.expectEqualStrings("echo", result.tool_invocations[0].tool_name);
}

test "agent runtime stops when the iteration budget is exhausted" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{.{ .tool_calls = &calls }},
    };
    var tool = MockTool{};

    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{
        .budget = .{ .max_iterations = 2 },
    });
    runtime.setToolExecutor(tool.asExecutor());

    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "loop" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(AgentStopReason.budget_exhausted, result.stop_reason);
    try std.testing.expectEqual(@as(u32, 2), result.iterations);
    try std.testing.expectEqual(@as(usize, 2), tool.calls);
}

test "agent runtime falls back to the next provider" {
    var primary = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{.{ .content = "never" }},
        .fail = true,
    };
    var secondary = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{.{ .content = "from fallback" }},
    };

    var runtime = AgentRuntime.init(std.testing.allocator, primary.asProvider(), .{});
    runtime.setFallback(.{ .providers = &.{secondary.asProvider()} });

    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "hello" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("from fallback", result.content.?);
    try std.testing.expectEqual(AgentStopReason.completed, result.stop_reason);
}

test "agent runtime fails when no provider can answer" {
    var primary = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{.{ .content = "never" }},
        .fail = true,
    };

    var runtime = AgentRuntime.init(std.testing.allocator, primary.asProvider(), .{});

    try std.testing.expectError(error.ProviderRequestFailed, runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "hello" }},
    }));
}

const CompressSpy = struct {
    fires: usize = 0,

    fn onCompress(ctx: *anyopaque) void {
        const self: *CompressSpy = @ptrCast(@alignCast(ctx));
        self.fires += 1;
    }
};

test "agent runtime notifies the context window compression threshold" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{
            .{ .tool_calls = &calls },
            .{ .tool_calls = &calls },
            .{ .content = "done" },
        },
    };
    var tool = MockTool{};
    var spy = CompressSpy{};

    // History is estimated at roughly 4 characters per token. The initial
    // "loop" message is tiny, but after the first tool round the history
    // grows past the 8-token window at a 0.5 threshold, so compression
    // must fire on later iterations as the transcript keeps growing.
    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{
        .context_window = .{ .max_tokens = 8, .compression_threshold = 0.5 },
        .callbacks = .{ .ctx = @ptrCast(&spy), .on_compress = CompressSpy.onCompress },
    });
    runtime.setToolExecutor(tool.asExecutor());

    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "loop" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("done", result.content.?);
    try std.testing.expectEqual(@as(u32, 15), result.usage.completion_tokens);
    // Final history estimate: user "loop" + assistant tool call + tool result.
    try std.testing.expectEqual(@as(u32, 9), runtime.config.context_window.used_tokens);
    try std.testing.expectEqual(@as(usize, 2), spy.fires);
}

test "agent runtime fails when a tool call fails" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{.{ .tool_calls = &calls }},
    };

    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{});

    try std.testing.expectError(error.ToolExecutorMissing, runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "use a tool" }},
    }));
}

const StreamSpy = struct {
    buffer: std.Io.Writer.Allocating,
    done_calls: usize = 0,

    fn onDelta(ctx: *anyopaque, content: []const u8, done: bool) void {
        const self: *StreamSpy = @ptrCast(@alignCast(ctx));
        if (done) {
            self.done_calls += 1;
            return;
        }
        self.buffer.writer.writeAll(content) catch {};
    }
};

test "agent runtime streams provider deltas through callbacks when configured" {
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{.{ .content = "streamed answer" }},
    };
    var spy = StreamSpy{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer spy.buffer.deinit();

    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{
        .stream = true,
        .callbacks = .{ .ctx = @ptrCast(&spy), .on_stream_delta = StreamSpy.onDelta },
    });
    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "hello" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("streamed answer", result.content.?);
    try std.testing.expectEqualStrings("streamed answer", spy.buffer.written());
    try std.testing.expectEqual(@as(usize, 1), spy.done_calls);
    try std.testing.expect(provider.seen_stream);
}

test "agent runtime truncates oversized tool results for history but keeps the full invocation" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{
            .{ .tool_calls = &calls },
            .{ .content = "done" },
        },
    };
    const payload = "{\"payload\":\"0123456789012345678901234567890123456789012345678901234567890123456789\"}";
    var tool = MockTool{ .result = payload };
    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{
        .compaction = .{ .enabled = true, .max_tool_result_bytes = 24 },
    });
    runtime.setToolExecutor(tool.asExecutor());

    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "use a tool" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("done", result.content.?);
    try std.testing.expectEqual(@as(u32, 1), result.compactions);
    try std.testing.expectEqual(@as(usize, 1), result.tool_invocations.len);
    try std.testing.expectEqualStrings(payload, result.tool_invocations[0].result_json);
    try std.testing.expectEqual(@as(usize, 24 + "\n...[truncated]".len), provider.last_tool_message_len);
}

test "agent runtime keeps protected tool results intact" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "read_file", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{
            .{ .tool_calls = &calls },
            .{ .content = "done" },
        },
    };
    const payload = "01234567890123456789012345678901234567890123456789";
    var tool = MockTool{ .result = payload };
    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{
        .compaction = .{
            .enabled = true,
            .max_tool_result_bytes = 8,
            .protected_tools = &.{"read_file"},
        },
    });
    runtime.setToolExecutor(tool.asExecutor());

    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "read a file" }},
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("done", result.content.?);
    try std.testing.expectEqual(@as(u32, 0), result.compactions);
    try std.testing.expectEqual(payload.len, provider.last_tool_message_len);
    try std.testing.expectEqualStrings(payload, result.tool_invocations[0].result_json);
}

test "agent runtime compacts history when compaction is enabled" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{
            .{ .tool_calls = &calls },
            .{ .tool_calls = &calls },
            .{ .tool_calls = &calls },
            .{ .tool_calls = &calls },
            .{ .tool_calls = &calls },
            .{ .content = "done" },
        },
    };
    var tool = MockTool{};
    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{
        .context_window = .{ .max_tokens = 16, .compression_threshold = 0.5 },
        .compaction = .{ .enabled = true, .keep_recent_messages = 2, .target_ratio = 0.5 },
    });
    runtime.setToolExecutor(tool.asExecutor());

    const messages = [_]Message{
        .{ .role = .system, .content = "sys" },
        .{ .role = .user, .content = "start 0123456789012345678901234567890123456789" },
    };
    var result = try runtime.run(.{ .model = "test-model", .messages = messages[0..] });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("done", result.content.?);
    try std.testing.expectEqual(@as(u32, 5), result.compactions);
    // Without compaction the golden transcript would reach 12 messages.
    try std.testing.expectEqual(@as(usize, 5), provider.max_seen_messages);
    try std.testing.expect(provider.saw_system_first);
    try std.testing.expect(runtime.config.context_window.used_tokens <= 8);
}

const exposure_tools = [_]llm.ToolSchema{
    .{ .name = "direct.one", .description = "always exposed", .parameters_schema = "{}" },
    .{ .name = "weather.get", .description = "Current weather for a city", .parameters_schema = "{}" },
    .{ .name = "shell.exec", .description = "Run a shell command", .parameters_schema = "{}" },
};

test "agent runtime exposes only direct tools and activates searched tools" {
    const search_calls = [_]llm.ToolCall{.{ .id = "s1", .name = "tool_search", .arguments = "{\"query\":\"weather\"}" }};
    const weather_calls = [_]llm.ToolCall{.{ .id = "w1", .name = "weather.get", .arguments = "{}" }};
    var provider = MockProvider{
        .allocator = std.testing.allocator,
        .responses = &.{
            .{ .tool_calls = &search_calls },
            .{ .tool_calls = &weather_calls },
            .{ .content = "done" },
        },
    };
    var tool = MockTool{ .result = "{\"temp\":22}" };
    var runtime = AgentRuntime.init(std.testing.allocator, provider.asProvider(), .{
        .tool_exposure = .{ .enabled = true, .direct = &.{"direct.one"} },
    });
    runtime.setToolExecutor(tool.asExecutor());

    var result = try runtime.run(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "weather?" }},
        .tools = &exposure_tools,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("done", result.content.?);
    // First call: direct.one + tool_search; later calls add weather.get.
    try std.testing.expectEqual(@as(usize, 2), provider.tool_counts[0]);
    try std.testing.expectEqual(@as(usize, 3), provider.tool_counts[1]);
    try std.testing.expectEqual(@as(usize, 3), provider.tool_counts[2]);
    // tool_search was handled by the runtime, so only weather.get reached the executor.
    try std.testing.expectEqual(@as(usize, 1), tool.calls);
    try std.testing.expectEqual(@as(usize, 2), result.tool_invocations.len);
    try std.testing.expectEqualStrings("tool_search", result.tool_invocations[0].tool_name);
    try std.testing.expect(std.mem.indexOf(u8, result.tool_invocations[0].result_json, "weather.get") != null);
    try std.testing.expectEqualStrings("weather.get", result.tool_invocations[1].tool_name);
}
