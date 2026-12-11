//! Transport that talks to an MCP server process over stdio.
//!
//! The server is spawned as a child process; requests are written as newline
//! delimited JSON to its stdin and responses are read from its stdout.

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("root.zig");

/// MCP transport backed by a child process.
pub const Stdio = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    stdin_file: std.Io.File,
    stdout_file: std.Io.File,

    const Self = @This();

    /// Spawn an MCP server process.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !Self {
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        errdefer child.kill(io);

        const stdin_file = child.stdin.?;
        child.stdin = null;
        const stdout_file = child.stdout.?;
        child.stdout = null;

        return .{
            .allocator = allocator,
            .io = io,
            .child = child,
            .stdin_file = stdin_file,
            .stdout_file = stdout_file,
        };
    }

    /// Terminate the server process and release the pipes.
    pub fn deinit(self: *Self) void {
        self.stdin_file.close(self.io);
        self.stdout_file.close(self.io);
        self.child.kill(self.io);
    }

    pub fn asTransport(self: *Self) mcp.McpTransport {
        return .{ .ptr = @ptrCast(self), .vtable = &.{ .send = send } };
    }

    fn send(ptr: *anyopaque, allocator: std.mem.Allocator, request: mcp.JsonRpcRequest) !mcp.JsonRpcResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const line = try mcp.encodeRequest(allocator, request);
        defer allocator.free(line);

        try self.stdin_file.writeStreamingAll(self.io, line);
        try self.stdin_file.writeStreamingAll(self.io, "\n");

        const response_line = try self.readLine(allocator);
        defer allocator.free(response_line);

        return mcp.decodeResponse(allocator, request.id, response_line);
    }

    /// Read one newline terminated line from the server.
    fn readLine(self: *Self, allocator: std.mem.Allocator) ![]u8 {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        defer buffer.deinit(allocator);

        var chunk: [1024]u8 = undefined;
        while (true) {
            const read = try self.stdout_file.readStreaming(self.io, &.{&chunk});
            if (read == 0) break;

            try buffer.appendSlice(allocator, chunk[0..read]);

            if (std.mem.indexOfScalar(u8, buffer.items, '\n')) |index| {
                return allocator.dupe(u8, buffer.items[0..index]);
            }
        }

        if (buffer.items.len == 0) return error.TransportClosed;
        return allocator.dupe(u8, buffer.items);
    }
};

test "stdio transport talks to a server process" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = std.Io.Threaded.global_single_threaded.*.io();
    const argv = [_][]const u8{
        "sh",
        "-c",
        "while IFS= read -r line; do printf '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"pong\":true}}\n'; done",
    };

    var stdio = try Stdio.init(std.testing.allocator, io, argv[0..]);
    defer stdio.deinit();

    const response = try stdio.asTransport().send(std.testing.allocator, .{ .id = 1, .method = "tools/list" });
    defer {
        if (response.result) |result| std.testing.allocator.free(result);
    }

    try std.testing.expectEqualStrings("{\"pong\":true}", response.result.?);
}
