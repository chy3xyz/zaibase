//! Echo provider — a deterministic, offline LLM provider.
//!
//! The echo provider exists so the agent loop, the swarm and the examples can
//! run without a network or an API key. It answers with a fixed script of
//! responses: while the script still has tool calls, the runtime executes them
//! and asks again; once the script is exhausted the provider returns its final
//! answer.
//!
//! Prompt assembly stays in the product layer — the provider only returns what
//! it was told to return.

const std = @import("std");
const llm = @import("../llm_provider.zig");

/// One scripted reply of the echo provider.
pub const ScriptedResponse = struct {
    /// Text answer; `null` when the step only carries tool calls.
    content: ?[]const u8 = null,
    /// Tool calls the provider asks the runtime to execute.
    tool_calls: []const llm.ToolCall = &.{},
};

/// Errors returned by the echo provider.
pub const EchoError = error{
    /// The provider was used after deinitialisation.
    ProviderDeinitialized,
} || std.mem.Allocator.Error;

/// Deterministic provider driven by a script of responses.
pub const EchoProvider = struct {
    allocator: std.mem.Allocator,
    /// Responses handed out in order; the last one repeats forever.
    script: []const ScriptedResponse,
    /// Name reported through the provider interface.
    name: []const u8 = "echo",
    /// Number of completions served so far.
    calls: usize = 0,
    deinitialized: bool = false,

    const Self = @This();

    const vtable = llm.LlmProvider.VTable{
        .complete = completeErased,
        .completeStream = completeStreamErased,
        .name = nameErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator, script: []const ScriptedResponse) Self {
        return .{ .allocator = allocator, .script = script };
    }

    /// Expose the provider through the erased interface.
    pub fn provider(self: *Self) llm.LlmProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn complete(self: *Self, request: llm.CompletionRequest) EchoError!llm.CompletionResponse {
        if (self.deinitialized) return error.ProviderDeinitialized;
        _ = request;

        const step = self.script[@min(self.calls, self.script.len - 1)];
        self.calls += 1;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const content: ?[]const u8 = if (step.content) |text|
            try arena.allocator().dupe(u8, text)
        else
            null;

        var calls: ?[]llm.ToolCall = null;
        if (step.tool_calls.len > 0) {
            const owned = try arena.allocator().alloc(llm.ToolCall, step.tool_calls.len);
            for (step.tool_calls, 0..) |call, index| {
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
            .usage = .{ .prompt_tokens = 1, .completion_tokens = 1 },
            .arena = arena,
        };
    }

    pub fn completeStream(self: *Self, request: llm.CompletionRequest, callback: llm.StreamCallback) EchoError!llm.CompletionResponse {
        var response = try self.complete(request);
        errdefer response.deinit();

        if (response.content) |text| {
            callback.on_delta(callback.ctx, text, false);
        }
        callback.on_delta(callback.ctx, "", true);
        return response;
    }

    pub fn deinit(self: *Self) void {
        self.deinitialized = true;
    }

    fn completeErased(ptr: *anyopaque, request: llm.CompletionRequest) llm.ProviderError!llm.CompletionResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.complete(request);
    }

    fn completeStreamErased(ptr: *anyopaque, request: llm.CompletionRequest, callback: llm.StreamCallback) llm.ProviderError!llm.CompletionResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.completeStream(request, callback);
    }

    fn nameErased(ptr: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.name;
    }

    fn deinitErased(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

/// Test helper collecting streamed deltas.
const StreamCollector = struct {
    chunks: usize = 0,
    done: bool = false,

    fn onDelta(ctx: *anyopaque, content: []const u8, done: bool) void {
        const self: *StreamCollector = @ptrCast(@alignCast(ctx));
        _ = content;
        self.chunks += 1;
        self.done = done;
    }
};

test "echo provider serves its script in order" {
    const script = [_]ScriptedResponse{
        .{ .content = "first" },
        .{ .content = "second" },
    };
    var provider = EchoProvider.init(std.testing.allocator, &script);

    var first = try provider.complete(.{ .model = "echo", .messages = &.{} });
    defer first.deinit();
    try std.testing.expectEqualStrings("first", first.content.?);

    var second = try provider.complete(.{ .model = "echo", .messages = &.{} });
    defer second.deinit();
    try std.testing.expectEqualStrings("second", second.content.?);

    // The last scripted response repeats once the script is exhausted.
    var third = try provider.complete(.{ .model = "echo", .messages = &.{} });
    defer third.deinit();
    try std.testing.expectEqualStrings("second", third.content.?);
    try std.testing.expectEqual(@as(usize, 3), provider.calls);
}

test "echo provider returns tool calls and survives deinit" {
    const calls = [_]llm.ToolCall{.{ .id = "c1", .name = "echo", .arguments = "{}" }};
    const script = [_]ScriptedResponse{.{ .tool_calls = &calls }};
    var provider = EchoProvider.init(std.testing.allocator, &script);

    var response = try provider.complete(.{ .model = "echo", .messages = &.{} });
    defer response.deinit();
    try std.testing.expect(response.content == null);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.?.len);
    try std.testing.expectEqualStrings("echo", response.tool_calls.?[0].name);

    provider.deinit();
    try std.testing.expectError(error.ProviderDeinitialized, provider.complete(.{ .model = "echo", .messages = &.{} }));
}

test "echo provider streams its answer through the callback" {
    const script = [_]ScriptedResponse{.{ .content = "streamed" }};
    var provider = EchoProvider.init(std.testing.allocator, &script);

    var collector = StreamCollector{};
    const callback = llm.StreamCallback{
        .ctx = @ptrCast(&collector),
        .on_delta = StreamCollector.onDelta,
    };

    var response = try provider.completeStream(.{ .model = "echo", .messages = &.{} }, callback);
    defer response.deinit();

    try std.testing.expectEqual(@as(usize, 2), collector.chunks);
    try std.testing.expect(collector.done);
}

test "echo provider reports its name" {
    const script = [_]ScriptedResponse{.{ .content = "x" }};
    var provider = EchoProvider.init(std.testing.allocator, &script);
    try std.testing.expectEqualStrings("echo", provider.provider().getName());
    provider.deinit();
}
