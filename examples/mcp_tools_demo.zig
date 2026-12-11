//! Demonstrates the MCP server tool registry and the client call chain.

const std = @import("std");
const zaibase = @import("zaibase");

/// A tool implementation: receives the raw JSON arguments, returns JSON.
const EchoTool = struct {
    fn call(_: *anyopaque, allocator: std.mem.Allocator, arguments_json: []const u8) anyerror![]u8 {
        return std.fmt.allocPrint(allocator, "{{\"echo\":{s}}}", .{arguments_json});
    }

    fn handler() zaibase.McpToolHandler {
        return .{ .ptr = @ptrCast(@constCast(&EchoTool)), .vtable = &.{ .call = call } };
    }
};

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();

    var server = zaibase.McpServer.init(allocator);
    defer server.deinit();

    try server.registerTool(.{
        .name = "echo",
        .description = "Echo the given text",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}",
    });
    try server.registerToolHandler("echo", EchoTool.handler());

    var transport = zaibase.McpInProcess.init(&server);
    var client = zaibase.McpClient.init(allocator);
    defer client.deinit();

    const tools = try client.listTools(transport.asTransport());
    defer allocator.free(tools);

    try std.Io.File.stdout().writeStreamingAll(io, tools);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");

    var result = try client.callTool(transport.asTransport(), "echo", "{\"text\":\"hello\"}");
    defer result.deinit(allocator);

    try std.Io.File.stdout().writeStreamingAll(io, result.content);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}
