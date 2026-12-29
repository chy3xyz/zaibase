const std = @import("std");

pub const HttpMethod = enum {
    GET,
    POST,

    fn toStd(self: HttpMethod) std.http.Method {
        return switch (self) {
            .GET => .GET,
            .POST => .POST,
        };
    }
};

pub const HttpHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const HttpRequest = struct {
    method: HttpMethod = .GET,
    url: []const u8,
    headers: []const HttpHeader = &.{},
    body: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
};

pub const HttpResponse = struct {
    status_code: u16,
    body: []u8,

    pub fn deinit(self: *HttpResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

/// Status reported by a streaming request. The body is not buffered inside
/// the response; it is delivered through `StreamSink`.
pub const HttpStreamStatus = struct {
    status_code: u16,
};

/// Errors a stream sink may report to stop the transfer early.
pub const StreamSinkError = error{StreamAborted};

/// Receives 2xx body bytes of a streaming request as they arrive.
pub const StreamSink = struct {
    ctx: *anyopaque,
    /// Called once per received chunk. Returning `error.StreamAborted` stops
    /// the transfer and surfaces `error.StreamAborted` from
    /// `HttpClient.sendStream`.
    on_chunk: *const fn (ctx: *anyopaque, chunk: []const u8) StreamSinkError!void,
};

/// Errors reported by `HttpClient.sendStream`.
pub const HttpStreamError = error{
    /// The transport failed before the response completed.
    TransportError,
    /// The sink asked to stop consuming the stream.
    StreamAborted,
} || std.mem.Allocator.Error;

pub const HttpClient = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        send: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, request: HttpRequest) anyerror!HttpResponse,
        /// Optional streaming transport. When present, `sendStream` uses it
        /// to deliver 2xx body bytes to the sink as they arrive. Clients that
        /// leave it null are still supported: `sendStream` buffers through
        /// `send` and pushes the whole body as one chunk.
        send_stream: ?*const fn (ptr: *anyopaque, allocator: std.mem.Allocator, request: HttpRequest, sink: StreamSink) HttpStreamError!HttpStreamStatus = null,
        name: *const fn (ptr: *anyopaque) []const u8,
        deinit: ?*const fn (ptr: *anyopaque, allocator: std.mem.Allocator) void = null,
    };

    pub fn send(self: HttpClient, allocator: std.mem.Allocator, request: HttpRequest) anyerror!HttpResponse {
        return self.vtable.send(self.ptr, allocator, request);
    }

    /// Send a request and deliver 2xx body bytes to `sink` incrementally.
    ///
    /// Non-2xx responses never reach the sink; their status code is returned
    /// so callers can apply their own retry policy.
    pub fn sendStream(self: HttpClient, allocator: std.mem.Allocator, request: HttpRequest, sink: StreamSink) HttpStreamError!HttpStreamStatus {
        if (self.vtable.send_stream) |send_stream| return send_stream(self.ptr, allocator, request, sink);

        var response = self.vtable.send(self.ptr, allocator, request) catch return error.TransportError;
        defer response.deinit(allocator);
        if (response.status_code >= 200 and response.status_code < 300) {
            sink.on_chunk(sink.ctx, response.body) catch return error.StreamAborted;
        }
        return .{ .status_code = response.status_code };
    }

    pub fn name(self: HttpClient) []const u8 {
        return self.vtable.name(self.ptr);
    }

    pub fn deinit(self: HttpClient, allocator: std.mem.Allocator) void {
        if (self.vtable.deinit) |deinit_fn| deinit_fn(self.ptr, allocator);
    }
};

pub const NativeHttpClient = struct {
    pub const Requester = *const fn (allocator: std.mem.Allocator, request: HttpRequest) anyerror!HttpResponse;

    requester: ?Requester = null,
    io: std.Io,

    const vtable = HttpClient.VTable{
        .send = sendErased,
        .send_stream = sendStreamErased,
        .name = nameErased,
        .deinit = null,
    };

    pub fn init(requester: ?Requester, io: std.Io) NativeHttpClient {
        return .{
            .requester = requester,
            .io = io,
        };
    }

    pub fn client(self: *NativeHttpClient) HttpClient {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    pub fn clientName() []const u8 {
        return "native";
    }

    pub fn send(self: *NativeHttpClient, allocator: std.mem.Allocator, request: HttpRequest) !HttpResponse {
        if (self.requester) |requester| return requester(allocator, request);
        return sendStd(allocator, self.io, request);
    }

    /// Stream a request. Injected requesters are buffered through
    /// `requester` and delivered as a single chunk; the native transport
    /// streams body bytes as the server sends them.
    pub fn sendStream(self: *NativeHttpClient, allocator: std.mem.Allocator, request: HttpRequest, sink: StreamSink) HttpStreamError!HttpStreamStatus {
        if (self.requester) |requester| {
            var response = requester(allocator, request) catch return error.TransportError;
            defer response.deinit(allocator);
            if (response.status_code >= 200 and response.status_code < 300) {
                sink.on_chunk(sink.ctx, response.body) catch return error.StreamAborted;
            }
            return .{ .status_code = response.status_code };
        }
        return sendStreamStd(allocator, self.io, request, sink);
    }

    pub fn sendErased(ptr: *anyopaque, allocator: std.mem.Allocator, request: HttpRequest) anyerror!HttpResponse {
        const self: *NativeHttpClient = @ptrCast(@alignCast(ptr));
        return self.send(allocator, request);
    }

    pub fn sendStreamErased(ptr: *anyopaque, allocator: std.mem.Allocator, request: HttpRequest, sink: StreamSink) HttpStreamError!HttpStreamStatus {
        const self: *NativeHttpClient = @ptrCast(@alignCast(ptr));
        return self.sendStream(allocator, request, sink);
    }

    pub fn nameErased(_: *anyopaque) []const u8 {
        return clientName();
    }
};

/// Adapts a `StreamSink` to `std.Io.Writer` so the response body reader can
/// push bytes into it without buffering the full response.
const SinkWriter = struct {
    sink: StreamSink,
    /// Set when the sink aborted so the transport can tell an abort from a
    /// genuine write/transport failure.
    aborted: bool = false,
    writer: std.Io.Writer,

    fn init(sink: StreamSink, buffer: []u8) SinkWriter {
        return .{
            .sink = sink,
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    fn push(self: *SinkWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        self.sink.on_chunk(self.sink.ctx, bytes) catch |err| switch (err) {
            error.StreamAborted => {
                self.aborted = true;
                return error.WriteFailed;
            },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SinkWriter = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            try self.push(w.buffer[0..w.end]);
            w.end = 0;
        }
        const slices = data[0 .. data.len - 1];
        const pattern = data[slices.len];
        var written: usize = 0;
        for (slices) |bytes| {
            try self.push(bytes);
            written += bytes.len;
        }
        if (pattern.len > 0) {
            for (0..splat) |_| {
                try self.push(pattern);
                written += pattern.len;
            }
        }
        return written;
    }
};

/// Native streaming transport: sends the request, reads the response head,
/// and forwards 2xx body bytes to `sink` while the body reader still has
/// data. Mirrors `std.http.Client.fetch` but exposes the status before the
/// body is consumed so error responses never reach the sink.
fn sendStreamStd(allocator: std.mem.Allocator, io: std.Io, request: HttpRequest, sink: StreamSink) HttpStreamError!HttpStreamStatus {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const uri = std.Uri.parse(request.url) catch return error.TransportError;

    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    for (request.headers) |header| {
        try headers.append(allocator, .{ .name = header.name, .value = header.value });
    }

    const redirect_behavior: std.http.Client.Request.RedirectBehavior = if (request.body == null)
        @fromBackingInt(@intCast(3))
    else
        .unhandled;

    var req = client.request(request.method.toStd(), uri, .{
        .redirect_behavior = redirect_behavior,
        .extra_headers = headers.items,
    }) catch return error.TransportError;
    defer req.deinit();

    if (request.body) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = req.sendBodyUnflushed(&.{}) catch return error.TransportError;
        body.writer.writeAll(payload) catch return error.TransportError;
        body.end() catch return error.TransportError;
        req.connection.?.flush() catch return error.TransportError;
    } else {
        req.sendBodiless() catch return error.TransportError;
    }

    const redirect_buffer = try allocator.alloc(u8, 8 * 1024);
    defer allocator.free(redirect_buffer);

    var response = req.receiveHead(redirect_buffer) catch return error.TransportError;
    const status_code: u16 = @intCast(@backingInt(response.head.status));
    if (status_code < 200 or status_code >= 300) {
        return .{ .status_code = status_code };
    }

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.TransportError,
    };
    defer if (response.head.content_encoding != .identity) allocator.free(decompress_buffer);

    var transfer_buffer: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

    // Use an unbuffered SinkWriter: every chunk the HTTP body reader produces
    // (a socket read / decoded chunk) is handed to the sink immediately.
    // Buffering here would delay SSE events until 4 KiB arrived or the stream
    // ended.
    var empty_buffer: [0]u8 = .{};
    var writer = SinkWriter.init(sink, &empty_buffer);
    _ = reader.streamRemaining(&writer.writer) catch |err| switch (err) {
        error.WriteFailed => return if (writer.aborted) error.StreamAborted else error.TransportError,
        error.ReadFailed => return error.TransportError,
    };
    writer.writer.flush() catch return if (writer.aborted) error.StreamAborted else error.TransportError;
    return .{ .status_code = status_code };
}

fn sendStd(allocator: std.mem.Allocator, io: std.Io, request: HttpRequest) !HttpResponse {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    for (request.headers) |header| {
        try headers.append(allocator, .{
            .name = header.name,
            .value = header.value,
        });
    }

    var writer = std.Io.Writer.Allocating.init(allocator);
    defer writer.deinit();

    // Note: std.http.Client does not expose a simple end-to-end per-request
    // timeout control here. The timeout field is still carried in the request
    // contract so injected requesters or future native implementations can honor
    // it consistently.
    const result = try client.fetch(.{
        .location = .{ .url = request.url },
        .method = request.method.toStd(),
        .payload = request.body,
        .extra_headers = headers.items,
        .response_writer = &writer.writer,
    });

    return .{
        .status_code = @backingInt(result.status),
        .body = try allocator.dupe(u8, writer.writer.buffer[0..writer.writer.end]),
    };
}

test "native http client can use injected requester" {
    const Mock = struct {
        fn mockRequest(allocator: std.mem.Allocator, req: HttpRequest) !HttpResponse {
            try std.testing.expectEqual(HttpMethod.POST, req.method);
            try std.testing.expectEqualStrings("https://example.test/echo", req.url);
            try std.testing.expectEqualStrings("payload", req.body.?);
            try std.testing.expectEqual(@as(usize, 1), req.headers.len);
            try std.testing.expectEqualStrings("x-test", req.headers[0].name);
            try std.testing.expectEqualStrings("123", req.headers[0].value);
            try std.testing.expectEqual(@as(?u32, 250), req.timeout_ms);
            return .{
                .status_code = 201,
                .body = try allocator.dupe(u8, "{\"ok\":true}"),
            };
        }
    };

    var client = NativeHttpClient.init(Mock.mockRequest, std.Io.Threaded.global_single_threaded.*.io());
    var response = try client.send(std.testing.allocator, .{
        .method = .POST,
        .url = "https://example.test/echo",
        .headers = &.{.{ .name = "x-test", .value = "123" }},
        .body = "payload",
        .timeout_ms = 250,
    });
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u16, 201), response.status_code);
    try std.testing.expectEqualStrings("{\"ok\":true}", response.body);
}

test "native http client streams through an injected requester as one chunk" {
    const Mock = struct {
        fn mockRequest(allocator: std.mem.Allocator, _: HttpRequest) !HttpResponse {
            return .{ .status_code = 200, .body = try allocator.dupe(u8, "hello stream") };
        }
    };
    var client = NativeHttpClient.init(Mock.mockRequest, std.Io.Threaded.global_single_threaded.*.io());

    const Collector = struct {
        buffer: std.Io.Writer.Allocating,
        chunks: usize = 0,

        fn onChunk(ctx: *anyopaque, chunk: []const u8) StreamSinkError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.chunks += 1;
            self.buffer.writer.writeAll(chunk) catch return error.StreamAborted;
        }
    };
    var collector: Collector = .{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();

    const status = try client.client().sendStream(std.testing.allocator, .{ .url = "https://example.test/stream" }, .{
        .ctx = @ptrCast(&collector),
        .on_chunk = Collector.onChunk,
    });
    try std.testing.expectEqual(@as(u16, 200), status.status_code);
    try std.testing.expectEqual(@as(usize, 1), collector.chunks);
    try std.testing.expectEqualStrings("hello stream", collector.buffer.written());
}

test "send stream skips error bodies and surfaces sink aborts" {
    const Mock = struct {
        const State = struct {
            status: u16 = 200,
            chunks: usize = 0,
        };
        var shared_state: ?*State = null;

        fn mockRequest(allocator: std.mem.Allocator, _: HttpRequest) !HttpResponse {
            const state = shared_state.?;
            return .{ .status_code = state.status, .body = try allocator.dupe(u8, "payload") };
        }

        fn onChunk(ctx: *anyopaque, _: []const u8) StreamSinkError!void {
            const state: *State = @ptrCast(@alignCast(ctx));
            state.chunks += 1;
            return error.StreamAborted;
        }
    };
    var state: Mock.State = .{};
    Mock.shared_state = &state;
    defer Mock.shared_state = null;

    var client = NativeHttpClient.init(Mock.mockRequest, std.Io.Threaded.global_single_threaded.*.io());

    // A 2xx body reaches the sink; the abort propagates as StreamAborted.
    try std.testing.expectError(error.StreamAborted, client.client().sendStream(std.testing.allocator, .{ .url = "https://example.test/stream" }, .{
        .ctx = @ptrCast(&state),
        .on_chunk = Mock.onChunk,
    }));
    try std.testing.expectEqual(@as(usize, 1), state.chunks);

    // Error responses return their status without sending body bytes to the sink.
    state.status = 503;
    state.chunks = 0;
    const status = try client.client().sendStream(std.testing.allocator, .{ .url = "https://example.test/stream" }, .{
        .ctx = @ptrCast(&state),
        .on_chunk = Mock.onChunk,
    });
    try std.testing.expectEqual(@as(u16, 503), status.status_code);
    try std.testing.expectEqual(@as(usize, 0), state.chunks);
}

test "http client without a streaming transport falls back to buffered send" {
    const Legacy = struct {
        const State = struct {
            chunks: usize = 0,
            buffer: std.Io.Writer.Allocating,
        };
        var shared_state: ?*State = null;

        const vtable = HttpClient.VTable{
            .send = sendErased,
            .name = nameErased,
        };

        fn sendErased(_: *anyopaque, allocator: std.mem.Allocator, _: HttpRequest) anyerror!HttpResponse {
            return .{ .status_code = 200, .body = try allocator.dupe(u8, "legacy body") };
        }

        fn nameErased(_: *anyopaque) []const u8 {
            return "legacy";
        }

        fn onChunk(ctx: *anyopaque, chunk: []const u8) StreamSinkError!void {
            const state: *State = @ptrCast(@alignCast(ctx));
            state.chunks += 1;
            state.buffer.writer.writeAll(chunk) catch return error.StreamAborted;
        }
    };
    var state: Legacy.State = .{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer state.buffer.deinit();
    Legacy.shared_state = &state;
    defer Legacy.shared_state = null;

    var dummy: u8 = 0;
    const client: HttpClient = .{ .ptr = @ptrCast(&dummy), .vtable = &Legacy.vtable };
    const status = try client.sendStream(std.testing.allocator, .{ .url = "https://example.test/legacy" }, .{
        .ctx = @ptrCast(&state),
        .on_chunk = Legacy.onChunk,
    });
    try std.testing.expectEqual(@as(u16, 200), status.status_code);
    try std.testing.expectEqual(@as(usize, 1), state.chunks);
    try std.testing.expectEqualStrings("legacy body", state.buffer.written());
}
