//! Demonstrates the agent runtime wired to the tooling substrate: a scripted
//! provider asks for a `weather.get` tool call, the runtime executes it through
//! `AgentToolExecutor` (ToolRegistry + ToolRunner + schema validation), feeds
//! the result back and receives the final answer.

const std = @import("std");
const zaibase = @import("zaibase");

/// Local tool registered in the tooling registry.
const WeatherTool = struct {
    fn call(ctx: *const zaibase.tooling.ToolContext) ![]u8 {
        const city = ctx.param("city").?.value.string;
        return std.fmt.allocPrint(
            ctx.allocator,
            "{{\"city\":\"{s}\",\"forecast\":\"sunny\",\"temperature_c\":22}}",
            .{city},
        );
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

    var registry = zaibase.tooling.ToolRegistry.init(allocator);
    defer registry.deinit();
    const params = [_]zaibase.core.validation.FieldDefinition{
        .{ .key = "city", .required = true, .value_kind = .string },
    };
    try registry.register(.{
        .id = "weather.get",
        .description = "Return the current weather for a city.",
        .params = params[0..],
        .native_handler = WeatherTool.call,
    });

    var effects_runtime = zaibase.EffectsRuntime.init(.{});
    var runner = zaibase.tooling.ToolRunner.init(allocator, &registry, &effects_runtime, null, null, null);
    var tool_executor = zaibase.AgentToolExecutor.init(allocator, &runner);
    defer tool_executor.deinit();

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
    defer provider.deinit();
    var runtime = zaibase.AgentRuntime.init(allocator, provider.provider(), .{
        .budget = .{ .max_iterations = 5 },
        .context_window = .{ .max_tokens = 8, .compression_threshold = 0.5 },
        .callbacks = .{ .ctx = @ptrCast(&compress_count), .on_compress = onCompress },
    });
    runtime.setToolExecutor(tool_executor.executor());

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
            .parameters_schema = "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}",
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

    const iterations_text = try std.fmt.allocPrint(allocator, "{d}", .{result.iterations});
    defer allocator.free(iterations_text);
    try stdout.writeStreamingAll(io, "iterations: ");
    try stdout.writeStreamingAll(io, iterations_text);
    try stdout.writeStreamingAll(io, "\n");
    try stdout.writeStreamingAll(io, "stop_reason: ");
    try stdout.writeStreamingAll(io, result.stop_reason.asText());
    try stdout.writeStreamingAll(io, "\n");
    if (result.content) |content| {
        const compress_text = try std.fmt.allocPrint(allocator, "{d}", .{compress_count});
        defer allocator.free(compress_text);
        try stdout.writeStreamingAll(io, "compress_events: ");
        try stdout.writeStreamingAll(io, compress_text);
        try stdout.writeStreamingAll(io, "\n");

        try stdout.writeStreamingAll(io, "answer: ");
        try stdout.writeStreamingAll(io, content);
        try stdout.writeStreamingAll(io, "\n");
    }
}
