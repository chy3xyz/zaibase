//! End-to-end integration tests for zaibase.
//!
//! Unit tests live next to the code in src/. These tests exercise real I/O
//! boundaries that unit tests replace with mocks:
//! - loopback HTTP servers for streaming (SSE) and retry behavior;
//! - an MCP stdio subprocess transport;
//! - workflow checkpoint resume across separate runner instances.

const std = @import("std");
const builtin = @import("builtin");
const zaibase = @import("zaibase");
const loopback = @import("support/loopback.zig");

const allocator = std.testing.allocator;

const DeltaCollector = struct {
    buffer: std.Io.Writer.Allocating,
    delta_calls: usize = 0,
    done_calls: usize = 0,
    saw_first: ?*std.atomic.Value(bool) = null,

    fn onDelta(ctx: *anyopaque, content: []const u8, done: bool) void {
        const self: *DeltaCollector = @ptrCast(@alignCast(ctx));
        if (done) {
            self.done_calls += 1;
            return;
        }
        self.delta_calls += 1;
        self.buffer.writer.writeAll(content) catch {};
        if (self.saw_first) |flag| flag.store(true, .release);
    }

    fn callback(self: *DeltaCollector) zaibase.agentkit.StreamCallback {
        return .{ .ctx = @ptrCast(self), .on_delta = onDelta };
    }
};

test "integration: http provider retries a 500 over real loopback http" {
    const plans = [_]loopback.Plan{
        .{ .json = .{ .status = 500, .body = "{\"error\":\"transient\"}" } },
        .{ .json = .{ .status = 200, .body = "{\"choices\":[{\"message\":{\"content\":\"recovered\"}}]}" } },
    };
    var server = try loopback.LoopbackServer.start(allocator, &plans);
    defer server.deinit(allocator);

    const base_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1", .{server.port()});
    defer allocator.free(base_url);

    const io = std.Io.Threaded.global_single_threaded.*.io();
    var native = zaibase.NativeHttpClient.init(null, io);
    var provider = zaibase.HttpProvider.init(allocator, native.client(), .{
        .base_url = base_url,
        .retry = .{ .retries = 2, .base_delay_ms = 0 },
    });
    defer provider.deinit();

    var response = try provider.complete(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "hi" }},
    });
    defer response.deinit();

    try std.testing.expectEqualStrings("recovered", response.content.?);
    server.join();
    try std.testing.expectEqual(@as(usize, 2), server.servedCount());
    try std.testing.expect(!server.failed());
}

test "integration: http provider streams sse incrementally over real loopback http" {
    var saw_first = std.atomic.Value(bool).init(false);
    var timed_out = std.atomic.Value(bool).init(false);

    const first_event =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n";
    const rest_events =
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}\n\n" ++
        "data: [DONE]\n\n";

    const plans = [_]loopback.Plan{.{
        .sse = .{
            .first_event = first_event,
            .rest_events = rest_events,
            .saw_first = &saw_first,
            .timed_out = &timed_out,
        },
    }};
    var server = try loopback.LoopbackServer.start(allocator, &plans);
    defer server.deinit(allocator);

    const base_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1", .{server.port()});
    defer allocator.free(base_url);

    const io = std.Io.Threaded.global_single_threaded.*.io();
    var native = zaibase.NativeHttpClient.init(null, io);
    var provider = zaibase.HttpProvider.init(allocator, native.client(), .{
        .base_url = base_url,
        .retry = .{ .retries = 0 },
    });
    defer provider.deinit();

    var collector = DeltaCollector{
        .buffer = std.Io.Writer.Allocating.init(allocator),
        .saw_first = &saw_first,
    };
    defer collector.buffer.deinit();

    var response = try provider.completeStream(.{
        .model = "test-model",
        .messages = &.{.{ .role = .user, .content = "hi" }},
    }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqualStrings("Hello", response.content.?);
    try std.testing.expectEqualStrings("Hello", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 2), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
    try std.testing.expectEqual(@as(u32, 3), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 2), response.usage.completion_tokens);

    server.join();
    try std.testing.expect(!timed_out.load(.acquire));
    try std.testing.expect(!server.failed());
}

test "integration: mcp stdio client calls tools through a real subprocess" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const script =
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\1/')
        \\  printf '{"jsonrpc":"2.0","id":%s,"result":{"echo":true}}\n' "${id:-1}"
        \\done
    ;

    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const argv = [_][]const u8{ "sh", "-c", script };
    var stdio = try zaibase.McpStdio.init(allocator, io, argv[0..]);
    defer stdio.deinit();

    var client = zaibase.McpClient.init(allocator);
    defer client.deinit();

    const listed = try client.listTools(stdio.asTransport());
    defer allocator.free(listed);
    try std.testing.expect(std.mem.find(u8, listed, "\"echo\":true") != null);

    var called = try client.callTool(stdio.asTransport(), "echo", "{\"text\":\"hi\"}");
    defer called.deinit(allocator);
    try std.testing.expect(!called.is_error);
    try std.testing.expect(std.mem.find(u8, called.content, "\"echo\":true") != null);
}

test "integration: workflow resumes from a file checkpoint across runner instances" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(base);
    const checkpoint_dir = try std.fmt.allocPrint(allocator, "{s}/checkpoints", .{base});
    defer allocator.free(checkpoint_dir);
    const marker_path = try std.fmt.allocPrint(allocator, "{s}/marker.txt", .{base});
    defer allocator.free(marker_path);
    const gate_path = try std.fmt.allocPrint(allocator, "{s}/gate", .{base});
    defer allocator.free(gate_path);

    const step0_script = try std.fmt.allocPrint(allocator, "printf 'step0\\n' >> '{s}'", .{marker_path});
    defer allocator.free(step0_script);
    const step1_script = try std.fmt.allocPrint(allocator, "test -f '{s}' && printf 'step1\\n'", .{gate_path});
    defer allocator.free(step1_script);

    const steps = [_]zaibase.WorkflowStep{
        .{ .shell = .{ .argv = &.{ "sh", "-c", step0_script } } },
        .{ .shell = .{ .argv = &.{ "sh", "-c", step1_script } } },
    };
    const definition = zaibase.WorkflowDefinition{
        .id = "integration.workflow.resume",
        .steps = steps[0..],
    };

    var app_context = try zaibase.AppContext.init(allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    var effects_runtime = zaibase.EffectsRuntime.init(.{});

    // First run: step 0 succeeds, step 1 fails because the gate file does not
    // exist yet. The checkpoint should stay at next_step_index = 1.
    {
        var store = zaibase.FileCheckpointStore.init(allocator, std.testing.io, checkpoint_dir);
        defer store.deinit();
        var runner = zaibase.WorkflowRunner.init(
            allocator,
            app_context.makeDispatcher(),
            &effects_runtime,
            app_context.logger,
            app_context.eventBus(),
            app_context.task_runner,
        );
        runner.setCheckpointStore(store.store());
        try std.testing.expectError(error.WorkflowStepFailed, runner.run(definition));
    }

    const marker_after_fail = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, marker_path, allocator, std.Io.Limit.limited(4096));
    defer allocator.free(marker_after_fail);
    try std.testing.expectEqualStrings("step0\n", marker_after_fail);

    {
        var gate = try std.Io.Dir.cwd().createFile(std.testing.io, gate_path, .{ .truncate = true });
        gate.close(std.testing.io);
    }

    // Second run: fresh store and runner pick up the checkpoint; step 0 must
    // not execute again and the workflow finishes successfully.
    {
        var store = zaibase.FileCheckpointStore.init(allocator, std.testing.io, checkpoint_dir);
        defer store.deinit();
        var runner = zaibase.WorkflowRunner.init(
            allocator,
            app_context.makeDispatcher(),
            &effects_runtime,
            app_context.logger,
            app_context.eventBus(),
            app_context.task_runner,
        );
        runner.setCheckpointStore(store.store());

        var result = try runner.run(definition);
        defer result.deinit(allocator);
        try std.testing.expectEqual(zaibase.WorkflowStatus.succeeded, result.status);
        try std.testing.expectEqual(@as(usize, 2), result.completed_steps);
        try std.testing.expect((try store.store().load(allocator, definition.id)) == null);
    }

    const marker_after_resume = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, marker_path, allocator, std.Io.Limit.limited(4096));
    defer allocator.free(marker_after_resume);
    try std.testing.expectEqualStrings("step0\n", marker_after_resume);
}
