//! Demonstrates workflow checkpoint persistence: a run that fails halfway
//! persists its progress; the next run resumes from the failed step instead
//! of repeating the step that already succeeded.

const std = @import("std");
const zaibase = @import("zaibase");

const Demo = struct {
    var flaky_calls: usize = 0;

    fn prepare(ctx: *const zaibase.CommandContext) anyerror![]u8 {
        return ctx.allocator.dupe(u8, "{\"step\":\"prepare\"}");
    }

    fn flaky(ctx: *const zaibase.CommandContext) anyerror![]u8 {
        flaky_calls += 1;
        if (flaky_calls == 1) return error.TemporaryFailure;
        return ctx.allocator.dupe(u8, "{\"step\":\"publish\"}");
    }

    fn finish(ctx: *const zaibase.CommandContext) anyerror![]u8 {
        return ctx.allocator.dupe(u8, "{\"step\":\"finish\"}");
    }
};

fn writeLine(io: std.Io, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();

    var app_context = try zaibase.AppContext.init(allocator, io, .{ .console_log_enabled = false });
    defer app_context.deinit();

    try app_context.command_registry.register(.{ .id = "demo.prepare", .method = "demo.prepare", .handler = Demo.prepare });
    try app_context.command_registry.register(.{ .id = "demo.flaky", .method = "demo.flaky", .handler = Demo.flaky });
    try app_context.command_registry.register(.{ .id = "demo.finish", .method = "demo.finish", .handler = Demo.finish });

    var effects_runtime = zaibase.EffectsRuntime.init(.{});
    var checkpoint_store = zaibase.FileCheckpointStore.init(allocator, io, ".zig-cache/zaibase-demo/workflow-checkpoints");
    defer checkpoint_store.deinit();

    var runner = zaibase.WorkflowRunner.init(
        allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );
    runner.setCheckpointStore(checkpoint_store.store());

    const steps = [_]zaibase.WorkflowStep{
        .{ .command = .{ .method = "demo.prepare" } },
        .{ .command = .{ .method = "demo.flaky" } },
        .{ .command = .{ .method = "demo.finish" } },
    };

    try writeLine(io, "first run (expected to fail at step 1):\n");
    if (runner.run(.{ .id = "demo.workflow.persistence", .steps = steps[0..] })) |result_value| {
        var result = result_value;
        defer result.deinit(allocator);
        try writeLine(io, "unexpected success\n");
    } else |err| {
        const line = try std.fmt.allocPrint(allocator, "stopped with {s}\n", .{@errorName(err)});
        defer allocator.free(line);
        try writeLine(io, line);
    }

    if (try checkpoint_store.store().load(allocator, "demo.workflow.persistence")) |loaded_value| {
        var loaded = loaded_value;
        defer loaded.deinit(allocator);
        const line = try std.fmt.allocPrint(allocator, "checkpoint persisted: next_step_index={d} completed_steps={d}\n", .{ loaded.next_step_index, loaded.completed_steps });
        defer allocator.free(line);
        try writeLine(io, line);
    }

    try writeLine(io, "second run (resumes from the checkpoint):\n");
    var result = try runner.run(.{ .id = "demo.workflow.persistence", .steps = steps[0..] });
    defer result.deinit(allocator);

    const summary = try std.fmt.allocPrint(allocator, "status={s} completed_steps={d} last_output={s}\n", .{
        result.status.asText(),
        result.completed_steps,
        result.last_output_json orelse "null",
    });
    defer allocator.free(summary);
    try writeLine(io, summary);
    const calls = try std.fmt.allocPrint(allocator, "flaky handler calls={d} (step 0 was not repeated)\n", .{Demo.flaky_calls});
    defer allocator.free(calls);
    try writeLine(io, calls);
}
