//! MCP server — exposes registered tools over JSON-RPC.

const std = @import("std");
const mcp = @import("root.zig");
const client_mod = @import("client.zig");

/// Executes a tool that the server exposes.
pub const ToolHandler = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        call: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, arguments_json: []const u8) anyerror![]u8,
    };

    /// Run the tool. The returned buffer is owned by the caller.
    pub fn call(self: ToolHandler, allocator: std.mem.Allocator, arguments_json: []const u8) anyerror![]u8 {
        return self.vtable.call(self.ptr, allocator, arguments_json);
    }
};

const HandlerEntry = struct {
    name: []u8,
    handler: ToolHandler,

    fn deinit(self: *HandlerEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

/// Serves the tools/list and tools/call methods over JSON-RPC.
pub const McpServer = struct {
    allocator: std.mem.Allocator,
    tools: std.ArrayListUnmanaged(mcp.ToolDefinition) = .empty,
    handlers: std.ArrayListUnmanaged(HandlerEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) McpServer {
        return .{ .allocator = allocator };
    }

    /// Register a tool that this server advertises.
    pub fn registerTool(self: *McpServer, tool: mcp.ToolDefinition) !void {
        try self.tools.append(self.allocator, tool);
    }

    /// Register the implementation of a tool.
    pub fn registerToolHandler(self: *McpServer, name: []const u8, handler: ToolHandler) !void {
        if (self.findHandler(name) != null) return error.DuplicateToolHandler;
        try self.handlers.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, name),
            .handler = handler,
        });
    }

    pub fn findHandler(self: *const McpServer, name: []const u8) ?ToolHandler {
        for (self.handlers.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.handler;
        }
        return null;
    }

    /// Handle a JSON-RPC request and return a response.
    ///
    /// The `result` payload of a successful response is owned by the server;
    /// release it with `freeResponse`.
    pub fn handleRequest(self: *McpServer, request: mcp.JsonRpcRequest) !mcp.JsonRpcResponse {
        if (std.mem.eql(u8, request.method, "tools/list")) {
            return .{ .id = request.id, .result = try self.serializeTools() };
        }
        if (std.mem.eql(u8, request.method, "tools/call")) {
            return self.handleToolCall(request);
        }
        return .{
            .id = request.id,
            .@"error" = .{ .code = -32601, .message = try self.allocator.dupe(u8, "Method not found") },
        };
    }

    /// Release the payload owned by a response produced by this server.
    pub fn freeResponse(self: *McpServer, response: mcp.JsonRpcResponse) void {
        if (response.result) |result| self.allocator.free(result);
        if (response.@"error") |err| self.allocator.free(err.message);
    }

    /// Dispatch a tools/call request to the registered handler.
    fn handleToolCall(self: *McpServer, request: mcp.JsonRpcRequest) !mcp.JsonRpcResponse {
        const params = request.params orelse return .{
            .id = request.id,
            .@"error" = .{ .code = -32602, .message = try self.allocator.dupe(u8, "Invalid params") },
        };

        var call = parseCallParams(self.allocator, params) catch return .{
            .id = request.id,
            .@"error" = .{ .code = -32602, .message = try self.allocator.dupe(u8, "Invalid params") },
        };
        defer call.deinit(self.allocator);

        const handler = self.findHandler(call.name) orelse return .{
            .id = request.id,
            .@"error" = .{ .code = -32601, .message = try self.allocator.dupe(u8, "Tool not found") },
        };

        const output = handler.call(self.allocator, call.arguments) catch |err| return .{
            .id = request.id,
            .@"error" = .{ .code = -32000, .message = try self.allocator.dupe(u8, @errorName(err)) },
        };

        return .{ .id = request.id, .result = output };
    }

    /// Serialize the registered tools as an MCP tools/list result.
    ///
    /// `input_schema` is embedded verbatim and therefore has to be a valid
    /// JSON object literal.
    fn serializeTools(self: *McpServer) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.allocator);

        try out.append(self.allocator, '[');
        for (self.tools.items, 0..) |tool, index| {
            if (index > 0) try out.append(self.allocator, ',');

            try out.appendSlice(self.allocator, "{\"name\":");
            try out.print(self.allocator, "{f}", .{std.json.fmt(tool.name, .{})});
            try out.appendSlice(self.allocator, ",\"description\":");
            try out.print(self.allocator, "{f}", .{std.json.fmt(tool.description, .{})});
            try out.appendSlice(self.allocator, ",\"inputSchema\":");
            try out.appendSlice(self.allocator, tool.input_schema);
            try out.append(self.allocator, '}');
        }
        try out.append(self.allocator, ']');

        return out.toOwnedSlice(self.allocator);
    }

    pub fn deinit(self: *McpServer) void {
        for (self.handlers.items) |*entry| entry.deinit(self.allocator);
        self.handlers.deinit(self.allocator);
        self.tools.deinit(self.allocator);
    }
};

/// Parameters of a tools/call request.
const CallParams = struct {
    name: []u8,
    arguments: []u8,

    fn deinit(self: *CallParams, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.arguments);
    }
};

/// Extract the tool name and the raw arguments of a tools/call request.
fn parseCallParams(allocator: std.mem.Allocator, params_json: []const u8) !CallParams {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, params_json, .{}) catch return error.InvalidParams;
    defer parsed.deinit();

    const object = switch (parsed.value) {
        .object => |value| value,
        else => return error.InvalidParams,
    };

    const name = switch (object.get("name") orelse return error.InvalidParams) {
        .string => |text| text,
        else => return error.InvalidParams,
    };

    var arguments = try allocator.dupe(u8, "{}");
    errdefer allocator.free(arguments);

    if (object.get("arguments")) |arguments_value| {
        var buffer: std.Io.Writer.Allocating = .init(allocator);
        defer buffer.deinit();

        var stringify: std.json.Stringify = .{ .writer = &buffer.writer };
        stringify.write(arguments_value) catch return error.InvalidParams;

        const raw = buffer.written();
        allocator.free(arguments);
        arguments = try allocator.dupe(u8, raw);
    }

    return .{
        .name = try allocator.dupe(u8, name),
        .arguments = arguments,
    };
}

/// Transport that forwards requests to an in-process MCP server.
pub const InProcess = struct {
    server: *McpServer,

    pub fn init(server: *McpServer) InProcess {
        return .{ .server = server };
    }

    pub fn asTransport(self: *InProcess) mcp.McpTransport {
        return .{ .ptr = @ptrCast(self), .vtable = &.{ .send = send } };
    }

    fn send(ptr: *anyopaque, allocator: std.mem.Allocator, request: mcp.JsonRpcRequest) anyerror!mcp.JsonRpcResponse {
        const self: *InProcess = @ptrCast(@alignCast(ptr));
        _ = allocator;
        return self.server.handleRequest(request);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const EchoHandler = struct {
    fn call(_: *anyopaque, allocator: std.mem.Allocator, arguments_json: []const u8) anyerror![]u8 {
        // The arguments arrive as raw JSON and are embedded verbatim.
        return std.fmt.allocPrint(allocator, "{{\"echo\":{s}}}", .{arguments_json});
    }

    fn handler() ToolHandler {
        return .{ .ptr = @ptrCast(@constCast(&EchoHandler)), .vtable = &.{ .call = call } };
    }
};

const FailingHandler = struct {
    fn call(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        return error.ToolFailed;
    }

    fn handler() ToolHandler {
        return .{ .ptr = @ptrCast(@constCast(&FailingHandler)), .vtable = &.{ .call = call } };
    }
};

test "server registers tool and handles list" {
    var s = McpServer.init(std.testing.allocator);
    defer s.deinit();

    try s.registerTool(.{ .name = "echo", .description = "Echo input", .input_schema = "{}" });

    const resp = try s.handleRequest(.{ .id = 1, .method = "tools/list" });
    defer s.freeResponse(resp);

    try std.testing.expectEqual(@as(u64, 1), resp.id);
    try std.testing.expect(resp.@"error" == null);
    try std.testing.expectEqualStrings(
        "[{\"name\":\"echo\",\"description\":\"Echo input\",\"inputSchema\":{}}]",
        resp.result.?,
    );
}

test "server serializes multiple tools" {
    var s = McpServer.init(std.testing.allocator);
    defer s.deinit();

    try s.registerTool(.{ .name = "a", .description = "first", .input_schema = "{}" });
    try s.registerTool(.{ .name = "b", .description = "second", .input_schema = "{\"type\":\"object\"}" });

    const resp = try s.handleRequest(.{ .id = 7, .method = "tools/list" });
    defer s.freeResponse(resp);

    try std.testing.expectEqualStrings(
        "[{\"name\":\"a\",\"description\":\"first\",\"inputSchema\":{}},{\"name\":\"b\",\"description\":\"second\",\"inputSchema\":{\"type\":\"object\"}}]",
        resp.result.?,
    );
}

test "server returns error for unknown method" {
    var s = McpServer.init(std.testing.allocator);
    defer s.deinit();

    const resp = try s.handleRequest(.{ .id = 1, .method = "unknown/method" });
    defer s.freeResponse(resp);

    try std.testing.expect(resp.@"error" != null);
    try std.testing.expectEqual(@as(i32, -32601), resp.@"error".?.code);
    try std.testing.expectEqual(@as(u64, 1), resp.id);
}

test "server dispatches tools/call to the registered handler" {
    var s = McpServer.init(std.testing.allocator);
    defer s.deinit();

    try s.registerTool(.{ .name = "echo", .description = "Echo input", .input_schema = "{}" });
    try s.registerToolHandler("echo", EchoHandler.handler());

    const resp = try s.handleRequest(.{
        .id = 3,
        .method = "tools/call",
        .params = "{\"name\":\"echo\",\"arguments\":{\"text\":\"hi\"}}",
    });
    defer s.freeResponse(resp);

    try std.testing.expect(resp.@"error" == null);
    try std.testing.expectEqualStrings("{\"echo\":{\"text\":\"hi\"}}", resp.result.?);
}

test "server reports unknown tools and handler failures" {
    var s = McpServer.init(std.testing.allocator);
    defer s.deinit();

    const unknown = try s.handleRequest(.{
        .id = 4,
        .method = "tools/call",
        .params = "{\"name\":\"missing\",\"arguments\":{}}",
    });
    defer s.freeResponse(unknown);
    try std.testing.expectEqual(@as(i32, -32601), unknown.@"error".?.code);

    try s.registerToolHandler("boom", FailingHandler.handler());
    const failed = try s.handleRequest(.{
        .id = 5,
        .method = "tools/call",
        .params = "{\"name\":\"boom\",\"arguments\":{}}",
    });
    defer s.freeResponse(failed);
    try std.testing.expectEqual(@as(i32, -32000), failed.@"error".?.code);

    const invalid = try s.handleRequest(.{ .id = 6, .method = "tools/call", .params = "not-json" });
    defer s.freeResponse(invalid);
    try std.testing.expectEqual(@as(i32, -32602), invalid.@"error".?.code);
}

test "client calls a tool through the in-process transport" {
    var server = McpServer.init(std.testing.allocator);
    defer server.deinit();

    try server.registerTool(.{ .name = "echo", .description = "Echo input", .input_schema = "{}" });
    try server.registerToolHandler("echo", EchoHandler.handler());

    var transport = InProcess.init(&server);
    var client = client_mod.McpClient.init(std.testing.allocator);
    defer client.deinit();

    var result = try client.callTool(transport.asTransport(), "echo", "{\"text\":\"hi\"}");
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.is_error);
    try std.testing.expectEqualStrings("{\"echo\":{\"text\":\"hi\"}}", result.content);

    const tools = try client.listTools(transport.asTransport());
    defer std.testing.allocator.free(tools);

    try std.testing.expectEqualStrings(
        "[{\"name\":\"echo\",\"description\":\"Echo input\",\"inputSchema\":{}}]",
        tools,
    );
}

test "client reports server errors" {
    var server = McpServer.init(std.testing.allocator);
    defer server.deinit();

    var transport = InProcess.init(&server);
    var client = client_mod.McpClient.init(std.testing.allocator);
    defer client.deinit();

    var result = try client.callTool(transport.asTransport(), "missing", "{}");
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("Tool not found", result.content);
}
