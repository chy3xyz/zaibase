//! Demonstrates the agent runtime: a scripted provider, one tool and one run.
//!
//! The echo provider plays the model. It first asks for a tool call; the
//! runtime executes the tool, feeds the result back and asks again; the
//! provider's second scripted reply is the final answer.

const std = @import("std");
const zaibase = @import("zaibase");

/// One local tool exposed to the agent.
///
/// The runtime dupe()s whatever execute() returns, so the tool owns the
/// buffer it allocates: it keeps the previous result and frees it on the
/// next call and on deinit.
const WeatherTool = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    last_result: ?[]u8 = null,

    fn execute(ptr: *anyopaque, tool_name: []const u8, arguments: []const u8) zaibase.ToolExecutionError![]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (!std.mem.eql(u8, tool_name, "weather.get")) return error.ToolExecutionRejected;
        if (self.last_result) |old| self.allocator.free(old);
        self.last_result = try std.fmt.allocPrint(self.allocator, "{{\"tool\":\"{s}\",\"arguments\":{s}}}", .{ tool_name, arguments });
        return self.last_result.?;
    }

    fn deinit(self: *Self) void {
        if (self.last_result) |old| self.allocator.free(old);
        self.last_result = null;
    }

    fn executor(self: *Self) zaibase.ToolExecutor {
        return .{ .ptr = @ptrCast(self), .vtable = &.{ .execute = execute } };
    }
};

/// Counts how often the runtime reports context-window pressure.
var compress_count: usize = 0;

fn onCompress(ctx: *anyopaque) void {
    const count: *usize = @ptrCast(@alignCast(ctx));
    count.* += 1;
}

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();
    const stdout = std.Io.File.stdout();

    // Scripted model: step 1 asks for a tool call, step 2 answers.
    const script = [_]zaibase.ScriptedResponse{
        .{
            .tool_calls = &.{.{
                .id = "call_1",
                .name = "weather.get",
                .arguments = "{\"city\":\"Zagreb\"}",
            }},
        },
        .{ .content = "The weather in Zagreb is sunny and 22 degrees." },
    };

    var provider = zaibase.EchoProvider.init(allocator, &script);
    var runtime = zaibase.AgentRuntime.init(allocator, provider.provider(), .{
        .budget = .{ .max_iterations = 5 },
        .context_window = .{ .max_tokens = 8, .compression_threshold = 0.5 },
        .callbacks = .{ .ctx = @ptrCast(&compress_count), .on_compress = onCompress },
    });
    defer provider.deinit();

    var weather = WeatherTool{ .allocator = allocator };
    defer weather.deinit();
    runtime.setToolExecutor(weather.executor());

    const messages = [_]zaibase.Message{
        .{ .role = .system, .content = "You are a helpful assistant." },
        .{ .role = .user, .content = "What is the weather in Zagreb?" },
    };

    var result = try runtime.run(.{
        .model = "echo-demo",
        .messages = messages[0..],
        .tools = &.{.{
            .name = "weather.get",
            .description = "Return the current weather for a city.",
            .parameters_schema = "{\"type\":\"object\"}",
        }},
    });
    defer result.deinit(allocator);

    for (result.tool_invocations) |invocation| {
        try stdout.writeStreamingAll(io, "tool: ");
        try stdout.writeStreamingAll(io, invocation.tool_name);
        try stdout.writeStreamingAll(io, "\n");
        try stdout.writeStreamingAll(io, "arguments: ");
        try stdout.writeStreamingAll(io, invocation.arguments);
        try stdout.writeStreamingAll(io, "\n");
        try stdout.writeStreamingAll(io, "result: ");
        try stdout.writeStreamingAll(io, invocation.result_json);
        try stdout.writeStreamingAll(io, "\n");
    }

    try stdout.writeStreamingAll(io, "iterations: ");
    try stdout.writeStreamingAll(io, try std.fmt.allocPrint(allocator, "{d}", .{result.iterations}));
    try stdout.writeStreamingAll(io, "\n");
    try stdout.writeStreamingAll(io, "stop_reason: ");
    try stdout.writeStreamingAll(io, result.stop_reason.asText());
    try stdout.writeStreamingAll(io, "\n");
    if (result.content) |content| {
        try stdout.writeStreamingAll(io, "compress_events: ");
        try stdout.writeStreamingAll(io, try std.fmt.allocPrint(allocator, "{d}", .{compress_count}));
        try stdout.writeStreamingAll(io, "\n");

        try stdout.writeStreamingAll(io, "answer: ");
        try stdout.writeStreamingAll(io, content);
        try stdout.writeStreamingAll(io, "\n");
    }
}
