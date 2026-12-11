//! MCP client — builds JSON-RPC requests and calls an MCP server.

const std = @import("std");
const mcp = @import("root.zig");

/// Result of a tool call.
pub const McpCallResult = struct {
    /// Payload returned by the server (tool output, or the error message).
    content: []u8,
    /// Whether the server reported an error.
    is_error: bool = false,

    pub fn deinit(self: *McpCallResult, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

/// Builds JSON-RPC requests for an MCP server.
///
/// The client owns the payload of every request it builds; release it with
/// `freeRequest` once the request has been written to the transport.
pub const McpClient = struct {
    allocator: std.mem.Allocator,
    transport: mcp.Transport = .stdio,
    next_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) McpClient {
        return .{ .allocator = allocator };
    }

    /// Build a JSON-RPC request for tools/list.
    pub fn buildListToolsRequest(self: *McpClient) mcp.JsonRpcRequest {
        const id = self.next_id;
        self.next_id += 1;
        return .{ .id = id, .method = "tools/list" };
    }

    /// Build a JSON-RPC request for tools/call.
    ///
    /// `arguments` must be a JSON object literal; it is embedded verbatim.
    pub fn buildCallToolRequest(self: *McpClient, name: []const u8, arguments: []const u8) !mcp.JsonRpcRequest {
        const id = self.next_id;
        self.next_id += 1;
        const params = try std.fmt.allocPrint(
            self.allocator,
            "{{\"name\":{f},\"arguments\":{s}}}",
            .{ std.json.fmt(name, .{}), arguments },
        );
        return .{ .id = id, .method = "tools/call", .params = params };
    }

    /// Release the payload owned by a request built by this client.
    pub fn freeRequest(self: *McpClient, request: mcp.JsonRpcRequest) void {
        if (request.params) |params| self.allocator.free(params);
    }

    /// Release the payload owned by a response.
    pub fn freeResponse(self: *McpClient, response: mcp.JsonRpcResponse) void {
        if (response.result) |result| self.allocator.free(result);
        if (response.@"error") |err| self.allocator.free(err.message);
    }

    /// Send a request over a transport and return the raw response.
    pub fn send(self: *McpClient, transport: mcp.McpTransport, request: mcp.JsonRpcRequest) !mcp.JsonRpcResponse {
        return transport.send(self.allocator, request);
    }

    /// List the tools a server exposes. The returned payload is owned.
    pub fn listTools(self: *McpClient, transport: mcp.McpTransport) ![]u8 {
        const request = self.buildListToolsRequest();
        defer self.freeRequest(request);

        const response = try transport.send(self.allocator, request);
        defer self.freeResponse(response);

        if (response.@"error") |_| {
            return error.McpServerRejected;
        }

        return self.allocator.dupe(u8, response.result orelse "[]");
    }

    /// Call a tool on a server.
    ///
    /// A server side error is reported through `is_error`, transport failures
    /// are returned as errors.
    pub fn callTool(
        self: *McpClient,
        transport: mcp.McpTransport,
        name: []const u8,
        arguments: []const u8,
    ) !McpCallResult {
        const request = try self.buildCallToolRequest(name, arguments);
        defer self.freeRequest(request);

        const response = try transport.send(self.allocator, request);
        defer self.freeResponse(response);

        if (response.@"error") |err| {
            return .{
                .content = try self.allocator.dupe(u8, err.message),
                .is_error = true,
            };
        }

        return .{ .content = try self.allocator.dupe(u8, response.result orelse "") };
    }

    pub fn deinit(_: *McpClient) void {}
};

test "client builds list request" {
    var c = McpClient.init(std.testing.allocator);
    defer c.deinit();

    const req = c.buildListToolsRequest();
    try std.testing.expectEqualStrings("tools/list", req.method);
    try std.testing.expectEqual(@as(u64, 1), req.id);
    const req2 = c.buildListToolsRequest();
    try std.testing.expectEqual(@as(u64, 2), req2.id);
}

test "client builds call request with encoded params" {
    var c = McpClient.init(std.testing.allocator);
    defer c.deinit();

    const req = try c.buildCallToolRequest("echo", "{\"text\":\"hi\"}");
    defer c.freeRequest(req);

    try std.testing.expectEqualStrings("tools/call", req.method);
    try std.testing.expectEqual(@as(u64, 1), req.id);
    try std.testing.expectEqualStrings(
        "{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}}",
        req.params.?,
    );
}

test "client escapes the tool name" {
    var c = McpClient.init(std.testing.allocator);
    defer c.deinit();

    const req = try c.buildCallToolRequest("we\"ird", "{}");
    defer c.freeRequest(req);

    try std.testing.expectEqualStrings(
        "{\"name\":\"we\\\"ird\",\"arguments\":{}}",
        req.params.?,
    );
}
