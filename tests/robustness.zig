//! Deterministic fuzzing, malformed-input and concurrency stress tests.
//!
//! Random inputs are produced by fixed-seed PRNGs so failures reproduce
//! verbatim. These tests assert safety properties (no crash, no leak, valid
//! JSON, exact accounting) rather than specific outputs for random inputs.

const std = @import("std");
const zaibase = @import("zaibase");

const allocator = std.testing.allocator;

fn randomJsonChar(random: std.Random) u8 {
    const byte = random.int(u8);
    if (byte < 32) return byte;
    const printable = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\"\\{}[]:, -_/";
    return printable[@as(usize, byte) % printable.len];
}

// ── Deterministic fuzzing / malformed input ─────────────────────────────────

test "robustness: workflow checkpoint parser rejects arbitrary fuzz input safely" {
    var prng = std.Random.DefaultPrng.init(0x5eed_cafe);
    const random = prng.random();
    const alphabet = "{}[]\":,0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ _-\\/\n\r\t";
    var buf: [192]u8 = undefined;
    var accepted: usize = 0;

    for (0..400) |_| {
        const len = random.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*byte| {
            byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        }
        const result = zaibase.WorkflowCheckpoint.fromJson(allocator, buf[0..len]);
        if (result) |checkpoint| {
            var owned = checkpoint;
            defer owned.deinit(allocator);
            accepted += 1;
            try std.testing.expect(owned.workflow_id.len <= buf.len);
        } else |err| {
            try std.testing.expect(err == error.InvalidCheckpoint);
        }
    }
    try std.testing.expect(accepted < 400);
}

test "robustness: renderJsonEvent emits valid json for fuzzed event names" {
    var prng = std.Random.DefaultPrng.init(0x0d15ea5e);
    const random = prng.random();
    const data_choices = [_][]const u8{ "{}", "{\"a\":1}", "[]", "\"text\"", "null", "true", "42" };
    var name_buf: [48]u8 = undefined;

    for (0..300) |_| {
        const name_len = random.uintLessThan(usize, name_buf.len);
        for (name_buf[0..name_len]) |*byte| {
            byte.* = random.int(u8) & 0x7f;
        }
        const seq: u64 = if ((random.int(u8) & 1) == 1) (random.int(u64) % 1_000_000) + 1 else 0;
        const data = data_choices[random.uintLessThan(usize, data_choices.len)];

        const json = try zaibase.renderJsonEvent(allocator, name_buf[0..name_len], seq, data);
        defer allocator.free(json);

        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        try std.testing.expectEqualStrings(name_buf[0..name_len], object.get("event").?.string);
        if (seq > 0) {
            try std.testing.expectEqual(@as(i64, @intCast(seq)), object.get("seq").?.integer);
        } else {
            try std.testing.expect(object.get("seq") == null);
        }
        try std.testing.expect(object.get("data") != null);
    }
}

test "robustness: capability manifest serializer escapes fuzzed keys and items" {
    var prng = std.Random.DefaultPrng.init(0x0badf00d);
    const random = prng.random();
    var key_buffers: [3][24]u8 = undefined;
    var item_buffers: [3][2][24]u8 = undefined;
    var item_slices: [3][2][]const u8 = undefined;
    var flag_key_buffers: [2][24]u8 = undefined;

    for (0..200) |_| {
        var groups: [3]zaibase.CapabilityGroup = undefined;
        const group_count: usize = random.int(u8) % 4;
        for (0..group_count) |group_index| {
            const key_len = 1 + @as(usize, random.int(u8)) % 12;
            key_buffers[group_index][0] = 'a' + @as(u8, @intCast(group_index));
            for (key_buffers[group_index][1..key_len]) |*byte| byte.* = randomJsonChar(random);
            for (0..2) |item_index| {
                const item_len = @as(usize, random.int(u8)) % 24;
                for (item_buffers[group_index][item_index][0..item_len]) |*byte| byte.* = randomJsonChar(random);
                item_slices[group_index][item_index] = item_buffers[group_index][item_index][0..item_len];
            }
            groups[group_index] = .{
                .key = key_buffers[group_index][0..key_len],
                .items = item_slices[group_index][0..],
            };
        }

        var flags: [2]zaibase.CapabilityFlag = undefined;
        const flag_count: usize = random.int(u8) % 3;
        for (0..flag_count) |flag_index| {
            const key_len = 1 + @as(usize, random.int(u8)) % 12;
            flag_key_buffers[flag_index][0] = 'f' + @as(u8, @intCast(flag_index));
            for (flag_key_buffers[flag_index][1..key_len]) |*byte| byte.* = randomJsonChar(random);
            flags[flag_index] = .{
                .key = flag_key_buffers[flag_index][0..key_len],
                .enabled = (random.int(u8) & 1) == 1,
            };
        }

        const manifest = zaibase.CapabilityManifest{
            .groups = groups[0..group_count],
            .flags = flags[0..flag_count],
        };
        const json = try zaibase.renderCapabilityManifestJson(allocator, manifest);
        defer allocator.free(json);

        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        try std.testing.expectEqual(groups[0..group_count].len + flags[0..flag_count].len, object.count());

        for (groups[0..group_count]) |group| {
            const items = object.get(group.key).?.array;
            try std.testing.expectEqual(group.items.len, items.items.len);
            for (group.items, items.items) |expected, actual| {
                try std.testing.expectEqualStrings(expected, actual.string);
            }
        }
        for (flags[0..flag_count]) |flag| {
            try std.testing.expectEqual(flag.enabled, object.get(flag.key).?.bool);
        }
    }
}

test "robustness: config parser handles fuzzed raw values without leaking" {
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const random = prng.random();
    const kinds = [_]zaibase.ValueKind{ .string, .integer, .boolean, .float, .object, .array, .enum_string };
    var buf: [64]u8 = undefined;

    for (0..350) |_| {
        const kind = kinds[random.int(u8) % kinds.len];
        const len = @as(usize, random.int(u8)) % buf.len;
        for (buf[0..len]) |*byte| {
            byte.* = randomJsonChar(random);
        }
        const result = zaibase.ConfigValueParser.parseRawValue(allocator, kind, buf[0..len]);
        if (result) |value| {
            var owned = value;
            owned.deinit(allocator);
        } else |err| {
            try std.testing.expect(err != error.OutOfMemory);
        }
    }
}

// ── Concurrency stress ──────────────────────────────────────────────────────

const ObserverWorker = struct {
    observer: *zaibase.MemoryObserver,
    iterations: usize,

    fn run(self: *ObserverWorker) void {
        for (0..self.iterations) |_| {
            self.observer.record("stress.event", "{\"ok\":true}");
        }
    }
};

test "stress: memory observer records concurrently without losing events" {
    const thread_count = 4;
    const iterations = 150;

    var observer = zaibase.MemoryObserver.init(allocator);
    defer observer.deinit();

    var workers: [thread_count]ObserverWorker = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{ .observer = &observer, .iterations = iterations };
        threads[index] = try std.Thread.spawn(.{}, ObserverWorker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    const expected = thread_count * iterations;
    try std.testing.expectEqual(@as(usize, expected), observer.count());
    const events = try observer.snapshot(allocator);
    defer {
        for (events) |*event| event.deinit(allocator);
        allocator.free(events);
    }
    try std.testing.expectEqual(@as(usize, expected), events.len);
    for (events) |event| {
        try std.testing.expectEqualStrings("stress.event", event.topic);
        try std.testing.expectEqualStrings("{\"ok\":true}", event.payload_json);
    }
    observer.flush();
    try std.testing.expectEqual(@as(usize, 1), observer.flush_count);
}

const MetricsWorker = struct {
    observer: *zaibase.MetricsObserver,
    iterations: usize,

    fn run(self: *MetricsWorker) void {
        for (0..self.iterations) |_| {
            self.observer.record("command.completed", "{\"durationMs\":1}");
            self.observer.record("task.queued", "{}");
            self.observer.record("task.running", "{}");
            self.observer.record("task.succeeded", "{\"durationMs\":2,\"result\":{}}");
            self.observer.flush();
        }
    }
};

test "stress: metrics observer counters stay exact under concurrency" {
    const thread_count = 4;
    const iterations = 75;

    var observer = zaibase.MetricsObserver.init();
    var workers: [thread_count]MetricsWorker = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{ .observer = &observer, .iterations = iterations };
        threads[index] = try std.Thread.spawn(.{}, MetricsWorker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    const total = thread_count * iterations;
    const snapshot = observer.snapshot();
    try std.testing.expectEqual(@as(usize, total * 4), snapshot.total_events);
    try std.testing.expectEqual(@as(usize, total), snapshot.command_completed);
    try std.testing.expectEqual(@as(usize, total), snapshot.task_queued);
    try std.testing.expectEqual(@as(usize, total), snapshot.task_running);
    try std.testing.expectEqual(@as(usize, total), snapshot.task_succeeded);
    try std.testing.expectEqual(@as(usize, 0), snapshot.active_tasks);
    try std.testing.expectEqual(@as(usize, 0), snapshot.queue_depth);
    try std.testing.expectEqual(@as(usize, total), snapshot.task_results_written);
    try std.testing.expectEqual(@as(u64, total * 2), snapshot.total_task_duration_ms);
    try std.testing.expectEqual(@as(usize, total), snapshot.task_duration_samples);
    try std.testing.expectEqual(@as(u64, total), snapshot.total_request_duration_ms);
    try std.testing.expectEqual(@as(usize, total), snapshot.flush_count);
    try std.testing.expect(snapshot.max_active_tasks >= 1);
    try std.testing.expect(snapshot.max_active_tasks <= total);
    try std.testing.expect(snapshot.max_queue_depth >= 1);
}

const BusWorker = struct {
    bus: *zaibase.MemoryEventBus,
    iterations: usize,

    fn run(self: *BusWorker) void {
        for (0..self.iterations) |_| {
            _ = self.bus.publish("stress.event", "{\"ok\":true}") catch {};
        }
    }
};

test "stress: event bus concurrent publishes keep unique sequence order" {
    const thread_count = 4;
    const iterations = 100;

    var bus = zaibase.MemoryEventBus.init(allocator);
    defer bus.deinit();

    var workers: [thread_count]BusWorker = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{ .bus = &bus, .iterations = iterations };
        threads[index] = try std.Thread.spawn(.{}, BusWorker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    const expected = thread_count * iterations;
    try std.testing.expectEqual(expected, bus.count());
    try std.testing.expectEqual(@as(u64, expected), bus.latestSeq());
    const events = try bus.snapshot(allocator);
    defer {
        for (events) |*event| event.deinit(allocator);
        allocator.free(events);
    }
    try std.testing.expectEqual(@as(usize, expected), events.len);
    for (events, 0..) |event, index| {
        try std.testing.expectEqual(@as(u64, index + 1), event.seq);
        try std.testing.expectEqualStrings("stress.event", event.topic);
    }
    const subscription_id = try bus.subscribe(&.{}, expected);
    var empty_batch = try bus.pollSubscription(allocator, subscription_id, 10);
    defer empty_batch.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_batch.events.len);
}

const EchoJob = struct {
    index: usize,

    fn run(ptr: *anyopaque, alloc: std.mem.Allocator) anyerror![]u8 {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return std.fmt.allocPrint(alloc, "{{\"id\":{d}}}", .{self.index});
    }

    fn deinit(ptr: *anyopaque, alloc: std.mem.Allocator) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        alloc.destroy(self);
    }
};

test "stress: task runner executes concurrent async jobs and joins them" {
    const job_count = 6;

    var runner = zaibase.TaskRunner.init(allocator);
    defer runner.deinit();

    var accepted: [job_count]zaibase.TaskAccepted = undefined;
    for (0..job_count) |index| {
        const job = try allocator.create(EchoJob);
        job.* = .{ .index = index };
        accepted[index] = try runner.submitJob("stress.job", null, .{
            .ptr = @ptrCast(job),
            .vtable = &.{ .run = EchoJob.run, .deinit = EchoJob.deinit },
        });
    }

    for (accepted, 0..) |task, index| {
        var summary = try runner.waitForCompletion(allocator, task.task_id, 5000);
        defer summary.deinit(allocator);
        try std.testing.expectEqual(zaibase.TaskState.succeeded, summary.state);
        try std.testing.expect(summary.result_json != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, summary.result_json.?, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, @intCast(index)), parsed.value.object.get("id").?.integer);
    }
    try std.testing.expectEqual(@as(usize, job_count), runner.count());
    try std.testing.expectEqual(@as(usize, job_count), runner.countByState(.succeeded));
}

const BudgetWorker = struct {
    budget: *zaibase.TokenBudget,
    tokens_per_iteration: u64,
    iterations: usize,

    fn run(self: *BudgetWorker) void {
        for (0..self.iterations) |_| {
            _ = self.budget.charge(self.tokens_per_iteration);
        }
    }
};

test "stress: token budget concurrent charges neither lose nor duplicate tokens" {
    const thread_count = 4;

    var budget = zaibase.TokenBudget.init(1000);
    try std.testing.expect(!budget.exhausted());
    try std.testing.expectEqual(@as(u64, 1000), budget.remaining());

    var workers: [thread_count]BudgetWorker = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| {
        worker.* = .{ .budget = &budget, .tokens_per_iteration = 3, .iterations = 100 };
        threads[index] = try std.Thread.spawn(.{}, BudgetWorker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(@as(u64, 1200), budget.usedTokens());
    try std.testing.expect(budget.exhausted());
    try std.testing.expectEqual(@as(u64, 0), budget.remaining());

    var partial = zaibase.TokenBudget.init(10_000);
    for (&workers, 0..) |*worker, index| {
        worker.* = .{ .budget = &partial, .tokens_per_iteration = 2, .iterations = 50 };
        threads[index] = try std.Thread.spawn(.{}, BudgetWorker.run, .{worker});
    }
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(@as(u64, 400), partial.usedTokens());
    try std.testing.expectEqual(@as(u64, 9600), partial.remaining());
    try std.testing.expect(!partial.exhausted());
}
