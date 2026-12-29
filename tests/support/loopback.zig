//! Minimal loopback HTTP server used by tests/integration.zig.
//!
//! One server instance serves a fixed plan: one HTTP request per accepted
//! connection, in order. It runs its own std.Io.Threaded instance so the
//! server loop and the test client can run concurrently.

const std = @import("std");

pub const Plan = union(enum) {
    json: JsonPlan,
    sse: SsePlan,
};

pub const JsonPlan = struct {
    status: u16 = 200,
    body: []const u8,
};

pub const SsePlan = struct {
    first_event: []const u8,
    rest_events: []const u8,
    /// Set by the client as soon as the first body chunk reaches it. The
    /// server waits for this before sending the rest, which proves the
    /// response body really arrived incrementally (not buffered).
    saw_first: *std.atomic.Value(bool),
    /// Set when the client did not acknowledge the first chunk in time.
    timed_out: *std.atomic.Value(bool),
    timeout_ms: u64 = 2000,
};

const State = struct {
    ready: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    served: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    plans: []const Plan,
};

var next_port = std.atomic.Value(u16).init(31200);

pub const LoopbackServer = struct {
    state: *State,
    thread: std.Thread,
    joined: bool = false,

    pub fn start(allocator: std.mem.Allocator, plan: []const Plan) !LoopbackServer {
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        state.* = .{ .plans = plan };

        const start_port = next_port.fetchAdd(53, .monotonic);
        const thread = try std.Thread.spawn(.{}, serverMain, .{ state, start_port });

        while (state.ready.load(.acquire) == 0) {
            std.Thread.yield() catch {};
        }
        if (state.ready.load(.acquire) != 1) {
            thread.join();
            return error.LoopbackStartFailed;
        }
        return .{ .state = state, .thread = thread };
    }

    pub fn port(self: *const LoopbackServer) u16 {
        return self.state.port.load(.acquire);
    }

    pub fn servedCount(self: *const LoopbackServer) usize {
        return self.state.served.load(.acquire);
    }

    pub fn failed(self: *const LoopbackServer) bool {
        return self.state.failed.load(.acquire);
    }

    pub fn join(self: *LoopbackServer) void {
        if (self.joined) return;
        self.thread.join();
        self.joined = true;
    }

    pub fn deinit(self: *LoopbackServer, allocator: std.mem.Allocator) void {
        self.join();
        allocator.destroy(self.state);
    }
};

fn serverMain(state: *State, start_port: u16) void {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var listener: std.Io.net.Server = undefined;
    var port: u16 = 0;
    var bound = false;
    var attempt: usize = 0;
    while (attempt < 100) : (attempt += 1) {
        port = start_port +% @as(u16, @intCast(attempt * 7));
        const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch break;
        listener = addr.listen(io, .{ .reuse_address = true }) catch |err| switch (err) {
            error.AddressInUse => continue,
            else => break,
        };
        bound = true;
        break;
    }
    if (!bound) {
        state.failed.store(true, .release);
        state.ready.store(2, .release);
        return;
    }
    defer listener.deinit(io);

    state.port.store(port, .release);
    state.ready.store(1, .release);

    for (state.plans) |plan| {
        const stream = listener.accept(io) catch {
            state.failed.store(true, .release);
            return;
        };
        serveOne(io, stream, plan) catch {
            state.failed.store(true, .release);
            return;
        };
        _ = state.served.fetchAdd(1, .acq_rel);
    }
}

fn serveOne(io: std.Io, stream: std.Io.net.Stream, plan: Plan) !void {
    defer stream.close(io);

    var read_buf: [8192]u8 = undefined;
    var write_buf: [8192]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);
    var req = try http_server.receiveHead();

    switch (plan) {
        .json => |json| {
            try req.respond(json.body, .{
                .status = @fromBackingInt(@intCast(json.status)),
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        },
        .sse => |sse| {
            var body_buf: [4096]u8 = undefined;
            var bw = try req.respondStreaming(&body_buf, .{ .respond_options = .{
                .keep_alive = false,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
            } });
            try bw.writer.writeAll(sse.first_event);
            try bw.writer.flush();
            try bw.flush();

            const started = std.Io.Timestamp.now(io, .real).toMilliseconds();
            while (!sse.saw_first.load(.acquire)) {
                if (std.Io.Timestamp.now(io, .real).toMilliseconds() - started > sse.timeout_ms) {
                    sse.timed_out.store(true, .release);
                    break;
                }
                std.Thread.yield() catch {};
            }

            try bw.writer.writeAll(sse.rest_events);
            try bw.writer.flush();
            try bw.end();
        },
    }
}
