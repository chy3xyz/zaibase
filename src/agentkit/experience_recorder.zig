//! Experience Recorder — closes the RSI loop by recording agent runs into
//! the evolution experience store.
//!
//! The recorder is intentionally decoupled from `AgentRuntime`: callers feed
//! run results (and optionally individual tool invocations) into the recorder,
//! which turns them into `evolution.Experience` entries. This keeps the
//! runtime free of evolution dependencies and lets products choose what to
//! record.
//!
//! Recording is observer-style: failures inside the store are swallowed and
//! counted, they never fail the caller (RULES 2.2).

const std = @import("std");
const evolution = @import("../evolution/experience.zig");
const runtime = @import("runtime.zig");
const llm = @import("llm_provider.zig");

/// Outcome mapping for a whole agent run.
pub fn runOutcome(stop_reason: runtime.AgentStopReason) evolution.ExperienceOutcome {
    return switch (stop_reason) {
        .completed => .success,
        .budget_exhausted => .partial,
        .provider_error, .tool_failed => .failure,
    };
}

/// One agent run recorded as experience.
pub const RunRecordInput = struct {
    model: []const u8,
    stop_reason: runtime.AgentStopReason,
    iterations: u32,
    usage: llm.TokenUsage = .{},
    tool_call_count: usize = 0,
    /// Optional detail text (e.g. the final answer snippet or error message).
    detail: []const u8 = "",
};

pub const ExperienceRecorder = struct {
    allocator: std.mem.Allocator,
    store: evolution.ExperienceStore,
    /// Number of experiences successfully recorded.
    recorded: usize = 0,
    /// Number of recording attempts that failed (store errors swallowed).
    dropped: usize = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, store: evolution.ExperienceStore) Self {
        return .{ .allocator = allocator, .store = store };
    }

    /// Record a whole agent run. Swallows store errors internally.
    pub fn recordRun(self: *Self, run_id: []const u8, input: RunRecordInput) void {
        const context = self.buildRunContext(input) catch {
            self.dropped += 1;
            return;
        };

        const action = std.fmt.allocPrint(self.allocator, "agent.run.{s}", .{input.stop_reason.asText()}) catch {
            self.allocator.free(context);
            self.dropped += 1;
            return;
        };

        const detail = if (input.detail.len > 0)
            self.allocator.dupe(u8, input.detail) catch {
                self.allocator.free(context);
                self.allocator.free(action);
                self.dropped += 1;
                return;
            }
        else
            "";

        const exp = evolution.Experience{
            .id = run_id,
            .action = action,
            .context_json = context,
            .outcome = runOutcome(input.stop_reason),
            .reward = switch (runOutcome(input.stop_reason)) {
                .success => 1.0,
                .partial => 0.5,
                .failure => 0.0,
            },
            .detail = detail,
            .tags = &.{ "agent", "run" },
        };

        // On success the store clones everything; the local copies stay owned
        // by the caller and are freed on every path, including store failures.
        if (self.store.record(exp)) {
            self.recorded += 1;
        } else |_| {
            self.dropped += 1;
        }
        self.allocator.free(action);
        self.allocator.free(context);
        if (detail.len > 0) self.allocator.free(detail);
    }

    /// Record a single tool invocation from a run. Swallows store errors.
    pub fn recordToolInvocation(
        self: *Self,
        run_id: []const u8,
        invocation: runtime.AgentToolInvocation,
    ) void {
        const context = std.fmt.allocPrint(
            self.allocator,
            "{{\"run\":\"{s}\",\"tool\":\"{s}\",\"arguments\":{s}}}",
            .{ run_id, invocation.tool_name, invocation.arguments },
        ) catch {
            self.dropped += 1;
            return;
        };

        const action = std.fmt.allocPrint(
            self.allocator,
            "tool.{s}",
            .{invocation.tool_name},
        ) catch {
            self.allocator.free(context);
            self.dropped += 1;
            return;
        };

        const exp = evolution.Experience{
            .id = run_id,
            .action = action,
            .context_json = context,
            .outcome = .success,
            .detail = invocation.result_json,
            .tags = &.{ "tool", "invocation" },
        };

        if (self.store.record(exp)) {
            self.recorded += 1;
        } else |_| {
            self.dropped += 1;
        }
        self.allocator.free(action);
        self.allocator.free(context);
    }

    fn buildRunContext(self: *Self, input: RunRecordInput) ![]u8 {
        return std.fmt.allocPrint(
            self.allocator,
            "{{\"model\":\"{s}\",\"iterations\":{d},\"prompt_tokens\":{d},\"completion_tokens\":{d},\"tool_calls\":{d}}}",
            .{
                input.model,
                input.iterations,
                input.usage.prompt_tokens,
                input.usage.completion_tokens,
                input.tool_call_count,
            },
        );
    }
};

// --- Tests ---

const testing = std.testing;

const TestStore = struct {
    allocator: std.mem.Allocator,
    native: evolution.NativeExperienceStore,
    last_action: []const u8 = "",
    last_context: []const u8 = "",
    last_outcome: evolution.ExperienceOutcome = .success,
    last_detail: []const u8 = "",

    const vtable = evolution.ExperienceStore.VTable{
        .record = recordErased,
        .recent = recentErased,
        .count = countErased,
        .clear = clearErased,
    };

    fn asStore(self: *TestStore) evolution.ExperienceStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn recordErased(ptr: *anyopaque, exp: evolution.Experience) anyerror!void {
        const self: *TestStore = @ptrCast(@alignCast(ptr));
        self.last_action = try self.allocator.dupe(u8, exp.action);
        self.last_context = try self.allocator.dupe(u8, exp.context_json);
        self.last_outcome = exp.outcome;
        self.last_detail = try self.allocator.dupe(u8, exp.detail);
        try self.native.record(exp);
    }

    fn recentErased(ptr: *anyopaque, allocator: std.mem.Allocator, limit: usize) anyerror![]evolution.Experience {
        const self: *TestStore = @ptrCast(@alignCast(ptr));
        return self.native.recent(allocator, limit);
    }

    fn countErased(ptr: *anyopaque) usize {
        const self: *TestStore = @ptrCast(@alignCast(ptr));
        return self.native.count();
    }

    fn clearErased(ptr: *anyopaque) void {
        const self: *TestStore = @ptrCast(@alignCast(ptr));
        self.native.clear();
    }
};

test "ExperienceRecorder records completed run as success" {
    var store = TestStore{ .allocator = testing.allocator, .native = evolution.NativeExperienceStore.init(testing.allocator, 8) };
    defer store.native.deinit();

    var recorder = ExperienceRecorder.init(testing.allocator, store.asStore());
    recorder.recordRun("run_1", .{
        .model = "echo-model",
        .stop_reason = .completed,
        .iterations = 2,
        .usage = .{ .prompt_tokens = 10, .completion_tokens = 5 },
        .tool_call_count = 1,
        .detail = "final answer",
    });

    try testing.expectEqual(@as(usize, 1), recorder.recorded);
    try testing.expectEqual(@as(usize, 0), recorder.dropped);
    try testing.expectEqualStrings("agent.run.completed", store.last_action);
    try testing.expectEqualStrings("{\"model\":\"echo-model\",\"iterations\":2,\"prompt_tokens\":10,\"completion_tokens\":5,\"tool_calls\":1}", store.last_context);
    try testing.expectEqual(evolution.ExperienceOutcome.success, store.last_outcome);
    try testing.expectEqualStrings("final answer", store.last_detail);
    try testing.expectEqual(@as(usize, 1), store.native.count());
    testing.allocator.free(store.last_action);
    testing.allocator.free(store.last_context);
    testing.allocator.free(store.last_detail);
}

test "ExperienceRecorder maps stop reasons to outcomes" {
    try testing.expectEqual(evolution.ExperienceOutcome.success, runOutcome(.completed));
    try testing.expectEqual(evolution.ExperienceOutcome.partial, runOutcome(.budget_exhausted));
    try testing.expectEqual(evolution.ExperienceOutcome.failure, runOutcome(.provider_error));
    try testing.expectEqual(evolution.ExperienceOutcome.failure, runOutcome(.tool_failed));
}

test "ExperienceRecorder records tool invocation" {
    var store = TestStore{ .allocator = testing.allocator, .native = evolution.NativeExperienceStore.init(testing.allocator, 8) };
    defer store.native.deinit();

    var recorder = ExperienceRecorder.init(testing.allocator, store.asStore());
    const invocation = runtime.AgentToolInvocation{
        .tool_name = try testing.allocator.dupe(u8, "search"),
        .arguments = try testing.allocator.dupe(u8, "{\"q\":\"zig\"}"),
        .result_json = try testing.allocator.dupe(u8, "{\"hits\":3}"),
    };
    defer {
        var inv = invocation;
        inv.deinit(testing.allocator);
    }

    recorder.recordToolInvocation("run_2", invocation);

    try testing.expectEqual(@as(usize, 1), recorder.recorded);
    try testing.expectEqualStrings("tool.search", store.last_action);
    try testing.expectEqualStrings("{\"run\":\"run_2\",\"tool\":\"search\",\"arguments\":{\"q\":\"zig\"}}", store.last_context);
    try testing.expectEqualStrings("{\"hits\":3}", store.last_detail);
    testing.allocator.free(store.last_action);
    testing.allocator.free(store.last_context);
    testing.allocator.free(store.last_detail);
}

test "ExperienceRecorder swallows store errors" {
    const FailingStore = struct {
        const vtable = evolution.ExperienceStore.VTable{
            .record = recordErased,
            .recent = recentErased,
            .count = countErased,
            .clear = clearErased,
        };

        fn asStore(ptr: *anyopaque) evolution.ExperienceStore {
            return .{ .ptr = ptr, .vtable = &vtable };
        }

        fn recordErased(_: *anyopaque, _: evolution.Experience) anyerror!void {
            return error.StoreFailed;
        }
        fn recentErased(_: *anyopaque, _: std.mem.Allocator, _: usize) anyerror![]evolution.Experience {
            return &.{};
        }
        fn countErased(_: *anyopaque) usize {
            return 0;
        }
        fn clearErased(_: *anyopaque) void {}
    };

    const ptr: *anyopaque = undefined;
    var recorder = ExperienceRecorder.init(testing.allocator, FailingStore.asStore(ptr));
    recorder.recordRun("run_3", .{
        .model = "m",
        .stop_reason = .completed,
        .iterations = 1,
    });

    try testing.expectEqual(@as(usize, 0), recorder.recorded);
    try testing.expectEqual(@as(usize, 1), recorder.dropped);

    var invocation = runtime.AgentToolInvocation{
        .tool_name = try testing.allocator.dupe(u8, "search"),
        .arguments = try testing.allocator.dupe(u8, "{}"),
        .result_json = try testing.allocator.dupe(u8, "ok"),
    };
    defer invocation.deinit(testing.allocator);
    recorder.recordToolInvocation("run_4", invocation);

    try testing.expectEqual(@as(usize, 0), recorder.recorded);
    try testing.expectEqual(@as(usize, 2), recorder.dropped);
}
