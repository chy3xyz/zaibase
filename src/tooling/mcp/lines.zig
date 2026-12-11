//! Newline delimited JSON transport.
//!
//! The framing lives in the framework, the byte stream does not: a product
//! can speak MCP over a process pipe, a socket or an in-memory buffer.

const std = @import("std");
const mcp = @import("root.zig");

/// Transport that exchanges newline delimited JSON with a peer.
pub const Lines = struct {
    allocator: std.mem.Allocator,
    /// Reads the next line without the delimiter. The result is owned by the caller.
    read_line: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8,
    /// Writes one line. The transport appends the delimiter.
    write_line: *const fn (ctx: *anyopaque, line: []const u8) anyerror!void,
    ctx: *anyopaque,

    const Self = @This();

    pub fn init(
        allocator: std.mem.Allocator,
        read_line: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8,
        write_line: *const fn (ctx: *anyopaque, line: []const u8) anyerror!void,
        ctx: *anyopaque,
    ) Self {
        return .{ .allocator = allocator, .read_line = read_line, .write_line = write_line, .ctx = ctx };
    }

    pub fn asTransport(self: *Self) mcp.McpTransport {
        return .{ .ptr = @ptrCast(self), .vtable = &.{ .send = send } };
    }

    fn send(ptr: *anyopaque, allocator: std.mem.Allocator, request: mcp.JsonRpcRequest) !mcp.JsonRpcResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const line = try mcp.encodeRequest(allocator, request);
        defer allocator.free(line);

        try self.write_line(self.ctx, line);

        const response_line = try self.read_line(self.ctx, allocator);
        defer allocator.free(response_line);

        return mcp.decodeResponse(allocator, request.id, response_line);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const TestPeer = struct {
    allocator: std.mem.Allocator,
    response: []const u8,
    request: ?[]u8 = null,

    fn readLine(ptr: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *TestPeer = @ptrCast(@alignCast(ptr));
        return allocator.dupe(u8, self.response);
    }

    fn writeLine(ptr: *anyopaque, line: []const u8) anyerror!void {
        const self: *TestPeer = @ptrCast(@alignCast(ptr));
        if (self.request) |existing| self.allocator.free(existing);
        self.request = try self.allocator.dupe(u8, line);
    }
};

test "lines transport encodes the request and decodes the response" {
    var peer = TestPeer{
        .allocator = std.testing.allocator,
        .response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}",
    };
    defer if (peer.request) |request| std.testing.allocator.free(request);

    var lines = Lines.init(std.testing.allocator, TestPeer.readLine, TestPeer.writeLine, &peer);

    const response = try lines.asTransport().send(std.testing.allocator, .{
        .id = 1,
        .method = "tools/call",
        .params = "{\"name\":\"echo\",\"arguments\":{}}",
    });
    defer {
        if (response.result) |result| std.testing.allocator.free(result);
    }

    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{}}}",
        peer.request.?,
    );
    try std.testing.expectEqualStrings("{\"ok\":true}", response.result.?);
}

test "lines transport decodes server errors" {
    var peer = TestPeer{
        .allocator = std.testing.allocator,
        .response = "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"Tool not found\"}}",
    };
    defer if (peer.request) |request| std.testing.allocator.free(request);

    var lines = Lines.init(std.testing.allocator, TestPeer.readLine, TestPeer.writeLine, &peer);

    const response = try lines.asTransport().send(std.testing.allocator, .{ .id = 7, .method = "tools/call" });
    defer {
        if (response.@"error") |err| std.testing.allocator.free(err.message);
    }

    try std.testing.expect(response.@"error" != null);
    try std.testing.expectEqual(@as(i32, -32601), response.@"error".?.code);
    try std.testing.expectEqualStrings("Tool not found", response.@"error".?.message);
}

test "lines transport rejects a mismatched response id" {
    var peer = TestPeer{
        .allocator = std.testing.allocator,
        .response = "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{}}",
    };
    defer if (peer.request) |request| std.testing.allocator.free(request);

    var lines = Lines.init(std.testing.allocator, TestPeer.readLine, TestPeer.writeLine, &peer);

    try std.testing.expectError(error.ResponseIdMismatch, lines.asTransport().send(std.testing.allocator, .{
        .id = 1,
        .method = "tools/list",
    }));
}
