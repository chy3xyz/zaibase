const std = @import("std");

pub const client = @import("client.zig");
pub const server = @import("server.zig");
pub const lines = @import("lines.zig");
pub const stdio = @import("stdio.zig");

pub const McpClient = client.McpClient;
pub const McpCallResult = client.McpCallResult;
pub const McpServer = server.McpServer;
pub const ToolHandler = server.ToolHandler;
pub const InProcess = server.InProcess;
pub const Lines = lines.Lines;
pub const Stdio = stdio.Stdio;

/// MCP JSON-RPC message types (MCP spec 2025-03-26).
pub const JsonRpcRequest = struct {
    jsonrpc: []const u8 = "2.0",
    id: u64,
    method: []const u8,
    params: ?[]const u8 = null,
};

pub const JsonRpcResponse = struct {
    jsonrpc: []const u8 = "2.0",
    id: u64,
    result: ?[]const u8 = null,
    @"error": ?JsonRpcError = null,
};

pub const JsonRpcError = struct {
    code: i32,
    message: []const u8,
    data: ?[]const u8 = null,
};

/// MCP tool definition — what a server advertises.
pub const ToolDefinition = struct {
    name: []const u8,
    description: []const u8,
    input_schema: []const u8,
};

/// MCP tool call result.
pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

/// Serialize a JSON value back into its raw representation.
pub fn rawJson(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();

    var stringify: std.json.Stringify = .{ .writer = &buffer.writer };
    try stringify.write(value);

    return allocator.dupe(u8, buffer.written());
}

/// Encode a request as a single JSON object (without the line delimiter).
pub fn encodeRequest(allocator: std.mem.Allocator, request: JsonRpcRequest) ![]u8 {
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(allocator);

    try buffer.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try buffer.print(allocator, "{d}", .{request.id});
    try buffer.appendSlice(allocator, ",\"method\":");
    try buffer.print(allocator, "{f}", .{std.json.fmt(request.method, .{})});
    if (request.params) |params| {
        try buffer.appendSlice(allocator, ",\"params\":");
        try buffer.appendSlice(allocator, params);
    }
    try buffer.append(allocator, '}');

    return buffer.toOwnedSlice(allocator);
}

/// Decode a JSON-RPC response.
///
/// The result and the error message are owned by the caller.
pub fn decodeResponse(allocator: std.mem.Allocator, expected_id: u64, line: []const u8) !JsonRpcResponse {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return error.InvalidResponse;
    defer parsed.deinit();

    const object = switch (parsed.value) {
        .object => |value| value,
        else => return error.InvalidResponse,
    };

    const id = switch (object.get("id") orelse return error.InvalidResponse) {
        .integer => |value| @as(u64, @intCast(value)),
        else => return error.InvalidResponse,
    };
    if (id != expected_id) return error.ResponseIdMismatch;

    var response = JsonRpcResponse{ .id = id };

    if (object.get("error")) |error_value| {
        const error_object = switch (error_value) {
            .object => |value| value,
            else => return error.InvalidResponse,
        };
        const code = switch (error_object.get("code") orelse return error.InvalidResponse) {
            .integer => |value| @as(i32, @intCast(value)),
            else => return error.InvalidResponse,
        };
        const message = switch (error_object.get("message") orelse return error.InvalidResponse) {
            .string => |value| value,
            else => return error.InvalidResponse,
        };
        response.@"error" = .{ .code = code, .message = try allocator.dupe(u8, message) };
        return response;
    }

    if (object.get("result")) |result_value| {
        response.result = try rawJson(allocator, result_value);
    }

    return response;
}

/// MCP transport kind.
pub const Transport = enum {
    stdio,
    http,
};

/// Transport used to exchange JSON-RPC messages with an MCP server.
///
/// The framework owns the protocol, not the wire: a stdio or http transport is
/// supplied by the product, the in-process transport in `server.zig` covers
/// local calls and tests.
pub const McpTransport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        send: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, request: JsonRpcRequest) anyerror!JsonRpcResponse,
        close: ?*const fn (ptr: *anyopaque) void = null,
    };

    pub fn send(self: McpTransport, allocator: std.mem.Allocator, request: JsonRpcRequest) anyerror!JsonRpcResponse {
        return self.vtable.send(self.ptr, allocator, request);
    }

    pub fn close(self: McpTransport) void {
        if (self.vtable.close) |close_fn| close_fn(self.ptr);
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "JsonRpcRequest defaults" {
    const req = JsonRpcRequest{ .id = 1, .method = "tools/list" };
    try std.testing.expectEqualStrings("2.0", req.jsonrpc);
    try std.testing.expectEqualStrings("tools/list", req.method);
}
