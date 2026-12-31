const std = @import("std");
const builtin = @import("builtin");
const app = @import("../app/root.zig");
const core = @import("../core/root.zig");
const effects = @import("../effects/root.zig");
const framework = @import("../root.zig");
const runtime = @import("../runtime/root.zig");
const definition = @import("definition.zig");
const state = @import("state.zig");
const step_types = @import("step_types.zig");
const checkpoint = @import("checkpoint.zig");

/// Errors a workflow run may report.
pub const WorkflowRunError = error{
    /// A step failed (dispatching a command, shell exit code, ...).
    WorkflowStepFailed,
    /// A retry step exhausted its attempts before running one.
    WorkflowRetryExhausted,
    /// An event step needed the event bus but none was configured.
    EventBusNotConfigured,
    /// A workflow lifecycle event could not be published.
    WorkflowEventPublishFailed,
    /// Observability (trace) setup failed.
    WorkflowObservabilityFailed,
    /// The checkpoint store could not persist or load progress.
    WorkflowCheckpointFailed,
} || std.mem.Allocator.Error;

/// Errors a workflow submission may report.
pub const WorkflowSubmitError = error{
    /// No task runner was configured on the workflow runner.
    TaskRunnerNotConfigured,
    /// The task runner rejected the job.
    TaskSubmitFailed,
} || std.mem.Allocator.Error;

pub const WorkflowRunner = struct {
    allocator: std.mem.Allocator,
    dispatcher: app.CommandDispatcher,
    effects: *effects.EffectsRuntime,
    logger: ?*core.logging.Logger = null,
    event_bus: ?runtime.EventBus = null,
    task_runner: ?*runtime.TaskRunner = null,
    /// Optional checkpoint store: when set, progress is persisted after every
    /// step and a later run resumes from the stored step index.
    checkpoint_store: ?checkpoint.WorkflowCheckpointStore = null,

    pub fn init(
        allocator: std.mem.Allocator,
        dispatcher: app.CommandDispatcher,
        effects_runtime: *effects.EffectsRuntime,
        logger: ?*core.logging.Logger,
        event_bus: ?runtime.EventBus,
        task_runner: ?*runtime.TaskRunner,
    ) WorkflowRunner {
        return .{
            .allocator = allocator,
            .dispatcher = dispatcher,
            .effects = effects_runtime,
            .logger = logger,
            .event_bus = event_bus,
            .task_runner = task_runner,
        };
    }

    /// Attach a checkpoint store: progress is persisted after every step and
    /// the next run resumes from the stored step index.
    pub fn setCheckpointStore(self: *WorkflowRunner, store: checkpoint.WorkflowCheckpointStore) void {
        self.checkpoint_store = store;
    }

    pub fn run(self: *WorkflowRunner, workflow: definition.WorkflowDefinition) WorkflowRunError!state.WorkflowRunResult {
        var method_trace: ?framework.MethodTrace = null;
        var summary_trace: ?framework.SummaryTrace = null;
        if (self.logger) |logger| {
            method_trace = framework.MethodTrace.begin(
                self.allocator,
                logger,
                "WorkflowRunner.run",
                workflow.id,
                500,
            ) catch return error.WorkflowObservabilityFailed;
            summary_trace = framework.SummaryTrace.begin(
                self.allocator,
                logger,
                "WorkflowRunner.run",
                500,
            ) catch {
                if (method_trace) |*trace| trace.deinit();
                return error.WorkflowObservabilityFailed;
            };
        }
        defer {
            if (method_trace) |*trace| trace.deinit();
            if (summary_trace) |*trace| trace.deinit();
        }

        // Resume from a stored checkpoint when one exists for this workflow
        // and was written against the same definition (fingerprint and step
        // count both match).
        var resume_index: usize = 0;
        var loaded_checkpoint: ?checkpoint.WorkflowCheckpoint = null;
        const definition_hash = workflow.fingerprint();
        if (self.checkpoint_store) |store| {
            loaded_checkpoint = store.load(self.allocator, workflow.id) catch |err| switch (err) {
                // A corrupt checkpoint restarts the workflow from zero instead
                // of wedging every future run.
                error.InvalidCheckpoint => blk: {
                    store.clear(self.allocator, workflow.id) catch {};
                    break :blk null;
                },
                else => return error.WorkflowCheckpointFailed,
            };
            if (loaded_checkpoint) |stored| {
                const resumable = stored.definition_hash != 0 and
                    stored.definition_hash == definition_hash and
                    stored.total_steps == workflow.steps.len and
                    stored.next_step_index <= workflow.steps.len;
                if (!resumable) {
                    // The checkpoint belongs to a changed definition or a
                    // legacy writer; discard it so the run starts clean.
                    store.clear(self.allocator, workflow.id) catch {};
                    var stale = loaded_checkpoint.?;
                    stale.deinit(self.allocator);
                    loaded_checkpoint = null;
                }
            }
        }
        defer if (loaded_checkpoint) |*entry| entry.deinit(self.allocator);

        try self.emitEvent("workflow.started", workflow.id, null);
        self.logInfo("workflow started", workflow.id, &.{
            framework.LogField.int("step_count", @intCast(workflow.steps.len)),
        });
        var result: state.WorkflowRunResult = .{
            .status = .running,
            .completed_steps = 0,
        };
        errdefer result.deinit(self.allocator);
        errdefer {
            result.status = .failed;
            if (method_trace) |*trace| trace.finishError("WorkflowRunFailed", null, false);
            if (summary_trace) |*trace| trace.finishError(.system);
        }

        if (loaded_checkpoint) |stored| {
            resume_index = stored.next_step_index;
            result.completed_steps = stored.completed_steps;
            if (stored.last_output_json) |value| {
                result.last_output_json = try self.allocator.dupe(u8, value);
            }
        }

        // Failure ledger: populated only when the workflow continues after a
        // failing step (workflow.continue_on_error), mirroring the swarm's
        // failed-agent ledger.
        var failures: std.ArrayListUnmanaged(state.StepFailure) = .empty;
        errdefer {
            for (failures.items) |*failure| failure.deinit(self.allocator);
            failures.deinit(self.allocator);
        }

        for (workflow.steps, 0..) |step, index| {
            if (index < resume_index) continue;

            const step_result = self.executeStep(step) catch |err| {
                if (!workflow.continue_on_error) {
                    // The run is abandoned; errdefer releases the result.
                    return err;
                }
                try failures.append(self.allocator, .{
                    .index = index,
                    .error_name = try self.allocator.dupe(u8, @errorName(err)),
                });
                self.logInfo("workflow step failed", workflow.id, &.{
                    framework.LogField.int("step_index", @intCast(index)),
                    framework.LogField.string("error", @errorName(err)),
                });
                try self.persistCheckpoint(workflow, index + 1, &result);
                continue;
            };
            if (step_result) |output| {
                if (result.last_output_json) |value| self.allocator.free(value);
                result.last_output_json = output;
            }
            result.completed_steps += 1;
            try self.persistCheckpoint(workflow, index + 1, &result);
        }

        result.failed = try failures.toOwnedSlice(self.allocator);
        result.status = if (result.failed.len > 0) .partial_succeeded else .succeeded;
        if (self.checkpoint_store) |store| {
            // The run finished; a stale checkpoint is harmless (it resumes at
            // the end), so cleanup failures are ignored.
            store.clear(self.allocator, workflow.id) catch {};
        }
        try self.emitEvent("workflow.completed", workflow.id, null);
        self.logInfo("workflow completed", workflow.id, &.{
            framework.LogField.int("completed_steps", @intCast(result.completed_steps)),
            framework.LogField.int("failed_steps", @intCast(result.failed.len)),
        });
        if (method_trace) |*trace| trace.finishSuccess(result.last_output_json orelse "", false);
        if (summary_trace) |*trace| trace.finishSuccess();
        return result;
    }

    /// Persist progress after a step when a checkpoint store is configured.
    fn persistCheckpoint(
        self: *WorkflowRunner,
        workflow: definition.WorkflowDefinition,
        next_step_index: usize,
        result: *const state.WorkflowRunResult,
    ) WorkflowRunError!void {
        const store = self.checkpoint_store orelse return;
        store.save(self.allocator, .{
            .workflow_id = workflow.id,
            .next_step_index = next_step_index,
            .completed_steps = result.completed_steps,
            .total_steps = workflow.steps.len,
            .definition_hash = workflow.fingerprint(),
            .last_output_json = if (result.last_output_json) |value| value else null,
            .updated_at_unix_ms = self.effects.clock.nowUnixMs(),
        }) catch return error.WorkflowCheckpointFailed;
    }

    fn executeStep(self: *WorkflowRunner, step: step_types.WorkflowStep) WorkflowRunError!?[]u8 {
        return switch (step) {
            .command => |command_step| try self.executeCommand(command_step),
            .shell => |shell_step| try self.executeShell(shell_step),
            .emit_event => |event_step| blk: {
                const bus = self.event_bus orelse return error.EventBusNotConfigured;
                _ = bus.publish(event_step.topic, event_step.payload_json) catch return error.WorkflowEventPublishFailed;
                // Event steps emit a side effect but do not become the
                // workflow's last output.
                break :blk null;
            },
            .retry => |retry_step| try self.executeRetry(retry_step),
        };
    }

    pub fn submit(self: *WorkflowRunner, workflow: definition.WorkflowDefinition) WorkflowSubmitError!framework.TaskAccepted {
        const runner = self.task_runner orelse return error.TaskRunnerNotConfigured;
        const job = try self.allocator.create(WorkflowJobData);
        job.* = WorkflowJobData.init(self.allocator, self, workflow) catch |err| {
            self.allocator.destroy(job);
            return err;
        };

        return runner.submitJob("workflow.run", workflow.id, .{
            .ptr = @ptrCast(job),
            .vtable = &.{
                .run = WorkflowJobData.run,
                .deinit = WorkflowJobData.deinit,
            },
        }) catch {
            WorkflowJobData.deinit(@ptrCast(job), self.allocator);
            return error.TaskSubmitFailed;
        };
    }

    fn executeCommand(self: *WorkflowRunner, step: step_types.CommandStep) WorkflowRunError![]u8 {
        var envelope = self.dispatcher.dispatch(.{
            .request_id = "workflow_command_step",
            .method = step.method,
            .params = step.params,
            .source = .@"test",
            .authority = .public,
        }, false) catch return error.WorkflowStepFailed;
        defer if (envelope.result) |*result| {
            switch (result.*) {
                .success_json => |json| self.allocator.free(json),
                else => {},
            }
        };

        if (!envelope.ok) {
            return error.WorkflowStepFailed;
        }
        return switch (envelope.result.?) {
            .success_json => |json| try self.allocator.dupe(u8, json),
            else => error.WorkflowStepFailed,
        };
    }

    fn executeShell(self: *WorkflowRunner, step: step_types.ShellStep) WorkflowRunError![]u8 {
        var result = self.effects.process_runner.run(self.allocator, .{
            .argv = step.argv,
            .cwd = step.cwd,
        }) catch return error.WorkflowStepFailed;
        defer result.deinit(self.allocator);
        if (result.exit_code != 0) return error.WorkflowStepFailed;
        return try self.allocator.dupe(u8, result.stdout);
    }

    fn executeRetry(self: *WorkflowRunner, step: step_types.RetryStep) WorkflowRunError![]u8 {
        var last_err: WorkflowRunError = error.WorkflowRetryExhausted;
        var attempt: usize = 0;
        while (attempt < step.attempts) : (attempt += 1) {
            const output = switch (step.target) {
                .command => |command_step| self.executeCommand(command_step),
                .shell => |shell_step| self.executeShell(shell_step),
            } catch |err| {
                last_err = err;
                if (step.delay_ms > 0) self.effects.clock.sleepMs(step.delay_ms);
                continue;
            };
            return output;
        }
        return last_err;
    }

    fn emitEvent(self: *WorkflowRunner, topic: []const u8, workflow_id: []const u8, error_code: ?[]const u8) WorkflowRunError!void {
        const bus = self.event_bus orelse return;
        const payload = if (error_code) |code|
            try std.fmt.allocPrint(self.allocator, "{{\"workflow_id\":\"{s}\",\"error_code\":\"{s}\"}}", .{ workflow_id, code })
        else
            try std.fmt.allocPrint(self.allocator, "{{\"workflow_id\":\"{s}\"}}", .{workflow_id});
        defer self.allocator.free(payload);
        _ = bus.publish(topic, payload) catch return error.WorkflowEventPublishFailed;
    }

    fn logInfo(self: *WorkflowRunner, message: []const u8, workflow_id: []const u8, fields: []const framework.LogField) void {
        const logger = self.logger orelse return;
        logger.child("workflow").child("runner").withField(framework.LogField.string("workflow_id", workflow_id)).info(message, fields);
    }
};

const WorkflowJobData = struct {
    runner: *WorkflowRunner,
    workflow_id: []u8,
    description: []u8,
    steps: []step_types.WorkflowStep,

    fn init(allocator: std.mem.Allocator, runner: *WorkflowRunner, workflow: definition.WorkflowDefinition) std.mem.Allocator.Error!WorkflowJobData {
        const steps = try allocator.alloc(step_types.WorkflowStep, workflow.steps.len);
        errdefer allocator.free(steps);
        @memcpy(steps, workflow.steps);
        const workflow_id = try allocator.dupe(u8, workflow.id);
        errdefer allocator.free(workflow_id);
        const description = try allocator.dupe(u8, workflow.description);

        return .{
            .runner = runner,
            .workflow_id = workflow_id,
            .description = description,
            .steps = steps,
        };
    }

    fn run(ptr: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
        const self: *WorkflowJobData = @ptrCast(@alignCast(ptr));
        var result = try self.runner.run(.{
            .id = self.workflow_id,
            .description = self.description,
            .steps = self.steps,
        });
        defer result.deinit(allocator);

        return std.fmt.allocPrint(allocator, "{{\"status\":{f},\"completed_steps\":{d}}}", .{
            std.json.fmt(result.status.asText(), .{}),
            result.completed_steps,
        });
    }

    fn deinit(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *WorkflowJobData = @ptrCast(@alignCast(ptr));
        allocator.free(self.workflow_id);
        allocator.free(self.description);
        allocator.free(self.steps);
        allocator.destroy(self);
    }
};

test "workflow runner executes sequential steps successfully" {
    const Demo = struct {
        fn call(_: *const app.CommandContext) anyerror![]const u8 {
            return std.testing.allocator.dupe(u8, "{\"ok\":true}");
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{
        .id = "demo.workflow",
        .method = "demo.workflow",
        .handler = Demo.call,
    });

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );

    const steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.workflow" } },
        .{ .emit_event = .{ .topic = "demo.event", .payload_json = "{\"phase\":\"done\"}" } },
    };
    var result = try runner.run(.{
        .id = "workflow.demo",
        .steps = steps[0..],
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(state.WorkflowStatus.succeeded, result.status);
    try std.testing.expectEqual(@as(usize, 2), result.completed_steps);
    try std.testing.expectEqualStrings("{\"ok\":true}", result.last_output_json.?);
}

test "workflow runner retries and succeeds" {
    const Demo = struct {
        var attempts: usize = 0;
        fn call(_: *const app.CommandContext) anyerror![]const u8 {
            attempts += 1;
            if (attempts < 2) return error.AccessDenied;
            return std.testing.allocator.dupe(u8, "{\"retry\":true}");
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{
        .id = "demo.retry",
        .method = "demo.retry",
        .handler = Demo.call,
    });

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );

    const steps = [_]step_types.WorkflowStep{
        .{ .retry = .{
            .attempts = 3,
            .target = .{ .command = .{ .method = "demo.retry" } },
        } },
    };
    var result = try runner.run(.{
        .id = "workflow.retry",
        .steps = steps[0..],
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(state.WorkflowStatus.succeeded, result.status);
    try std.testing.expectEqualStrings("{\"retry\":true}", result.last_output_json.?);
}

test "workflow runner retry fails after budget" {
    const command = switch (builtin.os.tag) {
        .windows => "exit /B 9",
        else => "exit 9",
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );

    const shell_args = switch (builtin.os.tag) {
        .windows => &[_][]const u8{ "cmd.exe", "/C", command },
        else => &[_][]const u8{ "sh", "-c", command },
    };

    const steps = [_]step_types.WorkflowStep{
        .{ .retry = .{
            .attempts = 2,
            .target = .{ .shell = .{ .argv = shell_args[0..] } },
        } },
    };

    try std.testing.expectError(error.WorkflowStepFailed, runner.run(.{
        .id = "workflow.retry.fail",
        .steps = steps[0..],
    }));
}

test "workflow runner can submit async workflow task" {
    const Demo = struct {
        fn call(_: *const app.CommandContext) anyerror![]const u8 {
            return std.testing.allocator.dupe(u8, "{\"submitted\":true}");
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{
        .id = "demo.async",
        .method = "demo.async",
        .handler = Demo.call,
    });

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );

    const steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.async" } },
    };
    const accepted = try runner.submit(.{
        .id = "workflow.async",
        .steps = steps[0..],
    });

    try std.testing.expectEqualStrings("queued", accepted.state);
    var summary = try app_context.task_runner.waitForCompletion(std.testing.allocator, accepted.task_id, 2000);
    defer summary.deinit(std.testing.allocator);
    try std.testing.expect(summary.state.isTerminal());
    try std.testing.expectEqual(runtime.TaskState.succeeded, summary.state);
}

test "workflow runner continues after failing step with continue_on_error" {
    const Demo = struct {
        fn call(_: *const app.CommandContext) anyerror![]u8 {
            return std.testing.allocator.dupe(u8, "{\"ok\":true}");
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{
        .id = "demo.isolated",
        .method = "demo.isolated",
        .handler = Demo.call,
    });

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );

    const steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.isolated" } },
        // Unregistered method: the dispatcher rejects it and the step fails.
        .{ .command = .{ .method = "demo.missing" } },
        .{ .command = .{ .method = "demo.isolated" } },
    };
    var result = try runner.run(.{
        .id = "workflow.isolated",
        .continue_on_error = true,
        .steps = steps[0..],
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(state.WorkflowStatus.partial_succeeded, result.status);
    try std.testing.expectEqual(@as(usize, 2), result.completed_steps);
    try std.testing.expectEqual(@as(usize, 1), result.failed.len);
    try std.testing.expectEqual(@as(usize, 1), result.failed[0].index);
    try std.testing.expectEqualStrings("WorkflowStepFailed", result.failed[0].error_name);
    try std.testing.expectEqualStrings("{\"ok\":true}", result.last_output_json.?);
}

test "workflow runner aborts on failing step by default" {
    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );

    const steps = [_]step_types.WorkflowStep{
        // Unregistered method: fails without continue_on_error.
        .{ .command = .{ .method = "demo.missing" } },
    };

    try std.testing.expectError(error.WorkflowStepFailed, runner.run(.{
        .id = "workflow.abort",
        .steps = steps[0..],
    }));
}

test "workflow runner releases outputs when aborting after a successful step" {
    const Demo = struct {
        fn call(_: *const app.CommandContext) anyerror![]u8 {
            return std.testing.allocator.dupe(u8, "{\"ok\":true}");
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{
        .id = "demo.release",
        .method = "demo.release",
        .handler = Demo.call,
    });

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );

    const steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.release" } },
        // Unregistered method: fails while continue_on_error stays false.
        .{ .command = .{ .method = "demo.missing" } },
    };

    // std.testing.allocator reports the leak of last_output_json if the
    // abandoned run is not released on the error path.
    try std.testing.expectError(error.WorkflowStepFailed, runner.run(.{
        .id = "workflow.release",
        .steps = steps[0..],
    }));
}

test "workflow runner resumes from a persisted checkpoint" {
    const Demo = struct {
        var first_calls: usize = 0;
        var second_calls: usize = 0;
        var flaky_calls: usize = 0;

        fn first(_: *const app.CommandContext) anyerror![]const u8 {
            first_calls += 1;
            return std.testing.allocator.dupe(u8, "{\"step\":1}");
        }
        fn second(_: *const app.CommandContext) anyerror![]const u8 {
            second_calls += 1;
            return std.testing.allocator.dupe(u8, "{\"step\":3}");
        }
        fn flaky(_: *const app.CommandContext) anyerror![]const u8 {
            flaky_calls += 1;
            if (flaky_calls == 1) return error.TemporaryFailure;
            return std.testing.allocator.dupe(u8, "{\"step\":2}");
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{ .id = "demo.first", .method = "demo.first", .handler = Demo.first });
    try app_context.command_registry.register(.{ .id = "demo.flaky", .method = "demo.flaky", .handler = Demo.flaky });
    try app_context.command_registry.register(.{ .id = "demo.second", .method = "demo.second", .handler = Demo.second });

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var memory_store = checkpoint.MemoryCheckpointStore.init(std.testing.allocator);
    defer memory_store.deinit();

    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );
    runner.setCheckpointStore(memory_store.store());

    const steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.first" } },
        .{ .command = .{ .method = "demo.flaky" } },
        .{ .command = .{ .method = "demo.second" } },
    };

    // First run: step 0 succeeds, step 1 fails, the run aborts.
    try std.testing.expectError(error.WorkflowStepFailed, runner.run(.{
        .id = "workflow.resume",
        .steps = steps[0..],
    }));
    try std.testing.expectEqual(@as(usize, 1), Demo.first_calls);
    try std.testing.expectEqual(@as(usize, 1), Demo.flaky_calls);
    try std.testing.expectEqual(@as(usize, 0), Demo.second_calls);

    var stored_checkpoint = (try memory_store.store().load(std.testing.allocator, "workflow.resume")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), stored_checkpoint.next_step_index);
    try std.testing.expectEqual(@as(usize, 1), stored_checkpoint.completed_steps);
    try std.testing.expectEqual(@as(usize, 3), stored_checkpoint.total_steps);
    try std.testing.expectEqualStrings("{\"step\":1}", stored_checkpoint.last_output_json.?);
    stored_checkpoint.deinit(std.testing.allocator);

    // Second run: resumes at step 1 without repeating step 0.
    var result = try runner.run(.{
        .id = "workflow.resume",
        .steps = steps[0..],
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(state.WorkflowStatus.succeeded, result.status);
    try std.testing.expectEqual(@as(usize, 3), result.completed_steps);
    try std.testing.expectEqualStrings("{\"step\":3}", result.last_output_json.?);
    try std.testing.expectEqual(@as(usize, 1), Demo.first_calls);
    try std.testing.expectEqual(@as(usize, 2), Demo.flaky_calls);
    try std.testing.expectEqual(@as(usize, 1), Demo.second_calls);

    // A completed run clears its checkpoint.
    try std.testing.expect((try memory_store.store().load(std.testing.allocator, "workflow.resume")) == null);
}

test "workflow runner resumes with a file checkpoint store" {
    const FileDemo = struct {
        var first_calls: usize = 0;
        var flaky_calls: usize = 0;

        fn first(_: *const app.CommandContext) anyerror![]const u8 {
            first_calls += 1;
            return std.testing.allocator.dupe(u8, "{\"step\":1}");
        }
        fn flaky(_: *const app.CommandContext) anyerror![]const u8 {
            flaky_calls += 1;
            if (flaky_calls == 1) return error.TemporaryFailure;
            return std.testing.allocator.dupe(u8, "{\"step\":2}");
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{ .id = "filedemo.first", .method = "filedemo.first", .handler = FileDemo.first });
    try app_context.command_registry.register(.{ .id = "filedemo.flaky", .method = "filedemo.flaky", .handler = FileDemo.flaky });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/checkpoints", .{tmp.sub_path[0..]});
    defer std.testing.allocator.free(dir_path);

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var file_store = checkpoint.FileCheckpointStore.init(std.testing.allocator, std.testing.io, dir_path);
    defer file_store.deinit();

    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );
    runner.setCheckpointStore(file_store.store());

    const steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "filedemo.first" } },
        .{ .command = .{ .method = "filedemo.flaky" } },
    };

    try std.testing.expectError(error.WorkflowStepFailed, runner.run(.{
        .id = "workflow.file.resume",
        .steps = steps[0..],
    }));
    try std.testing.expectEqual(@as(usize, 1), FileDemo.first_calls);

    var stored = (try file_store.store().load(std.testing.allocator, "workflow.file.resume")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), stored.next_step_index);
    stored.deinit(std.testing.allocator);

    var result = try runner.run(.{
        .id = "workflow.file.resume",
        .steps = steps[0..],
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(state.WorkflowStatus.succeeded, result.status);
    try std.testing.expectEqual(@as(usize, 2), result.completed_steps);
    try std.testing.expectEqual(@as(usize, 1), FileDemo.first_calls);
    try std.testing.expectEqual(@as(usize, 2), FileDemo.flaky_calls);
    try std.testing.expect((try file_store.store().load(std.testing.allocator, "workflow.file.resume")) == null);
}

test "workflow runner discards checkpoints written for a changed definition" {
    const Changed = struct {
        var first_calls: usize = 0;
        var other_calls: usize = 0;
        var failing_calls: usize = 0;

        fn first(_: *const app.CommandContext) anyerror![]const u8 {
            first_calls += 1;
            return std.testing.allocator.dupe(u8, "{\"step\":1}");
        }
        fn other(_: *const app.CommandContext) anyerror![]const u8 {
            other_calls += 1;
            return std.testing.allocator.dupe(u8, "{\"other\":true}");
        }
        fn failing(_: *const app.CommandContext) anyerror![]const u8 {
            failing_calls += 1;
            return error.TemporaryFailure;
        }
    };

    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();
    try app_context.command_registry.register(.{ .id = "changed.first", .method = "changed.first", .handler = Changed.first });
    try app_context.command_registry.register(.{ .id = "changed.other", .method = "changed.other", .handler = Changed.other });
    try app_context.command_registry.register(.{ .id = "changed.failing", .method = "changed.failing", .handler = Changed.failing });

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var memory_store = checkpoint.MemoryCheckpointStore.init(std.testing.allocator);
    defer memory_store.deinit();

    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        app_context.logger,
        app_context.eventBus(),
        app_context.task_runner,
    );
    runner.setCheckpointStore(memory_store.store());

    const steps_v1 = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "changed.first" } },
        .{ .command = .{ .method = "changed.failing" } },
        .{ .command = .{ .method = "changed.other" } },
    };
    const steps_v2 = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "changed.other" } },
        .{ .command = .{ .method = "changed.failing" } },
        .{ .command = .{ .method = "changed.other" } },
    };

    // Version 1: step 0 succeeds, step 1 fails, checkpoint stores progress.
    try std.testing.expectError(error.WorkflowStepFailed, runner.run(.{
        .id = "workflow.changed",
        .steps = steps_v1[0..],
    }));
    try std.testing.expectEqual(@as(usize, 1), Changed.first_calls);
    try std.testing.expectEqual(@as(usize, 1), Changed.failing_calls);

    // Version 2 keeps the id and the step count but rewrites step 0, so the
    // stored checkpoint must be dropped instead of resuming at step 1.
    try std.testing.expectError(error.WorkflowStepFailed, runner.run(.{
        .id = "workflow.changed",
        .steps = steps_v2[0..],
    }));
    try std.testing.expectEqual(@as(usize, 1), Changed.first_calls);
    try std.testing.expectEqual(@as(usize, 1), Changed.other_calls);
    try std.testing.expectEqual(@as(usize, 2), Changed.failing_calls);

    var stored = (try memory_store.store().load(std.testing.allocator, "workflow.changed")) orelse return error.TestUnexpectedResult;
    defer stored.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), stored.next_step_index);
    try std.testing.expectEqual(@as(usize, 1), stored.completed_steps);
    try std.testing.expectEqualStrings("{\"other\":true}", stored.last_output_json.?);
    try std.testing.expect(stored.definition_hash != 0);

    // A legacy checkpoint without a fingerprint (hash 0) is never resumed.
    try memory_store.store().save(std.testing.allocator, .{
        .workflow_id = "workflow.changed.legacy",
        .next_step_index = 1,
        .completed_steps = 1,
        .total_steps = 2,
    });
    const legacy_steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "changed.first" } },
        .{ .command = .{ .method = "changed.other" } },
    };
    var legacy_result = try runner.run(.{ .id = "workflow.changed.legacy", .steps = legacy_steps[0..] });
    defer legacy_result.deinit(std.testing.allocator);
    try std.testing.expectEqual(state.WorkflowStatus.succeeded, legacy_result.status);
    try std.testing.expectEqual(@as(usize, 2), Changed.first_calls);
    try std.testing.expectEqual(@as(usize, 2), Changed.other_calls);
}

test "workflow runner reports missing task runner and event bus" {
    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = WorkflowRunner.init(
        std.testing.allocator,
        app_context.makeDispatcher(),
        &effects_runtime,
        null,
        null,
        null,
    );

    const submit_steps = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.missing" } },
    };
    try std.testing.expectError(error.TaskRunnerNotConfigured, runner.submit(.{
        .id = "workflow.no_task_runner",
        .steps = submit_steps[0..],
    }));

    const event_steps = [_]step_types.WorkflowStep{
        .{ .emit_event = .{ .topic = "workflow.test", .payload_json = "{}" } },
    };
    try std.testing.expectError(error.EventBusNotConfigured, runner.run(.{
        .id = "workflow.no_event_bus",
        .steps = event_steps[0..],
    }));
}
