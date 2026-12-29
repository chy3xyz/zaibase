//! ReleaseSmall benchmark report run by `zig build bench`.
//!
//! It prints coarse throughput numbers for the substrate (swarm fan-out,
//! RAG indexing/query, logging) and is compiled with ReleaseSmall so the build
//! step can also enforce a binary-size gate. Timing numbers are informational;
//! only deterministic checks (all work completed) fail the step.

const std = @import("std");
const zaibase = @import("zaibase");

const BenchAgent = struct {
    role: []const u8,
    reply: []const u8,

    fn run(ptr: *anyopaque, ctx: *const zaibase.SwarmContext) anyerror![]u8 {
        const self: *BenchAgent = @ptrCast(@alignCast(ptr));
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *BenchAgent) zaibase.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

fn write(io: std.Io, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

fn nowNs(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

fn printElapsed(io: std.Io, label: []const u8, elapsed_ns: u64, extra: []const u8) !void {
    const ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;
    const line = try std.fmt.allocPrint(std.heap.smp_allocator, "{s}: {d:.3} ms{s}\n", .{ label, ms, extra });
    defer std.heap.smp_allocator.free(line);
    try write(io, line);
}

const bench_roles = [_][]const u8{
    "agent_00", "agent_01", "agent_02", "agent_03",
    "agent_04", "agent_05", "agent_06", "agent_07",
    "agent_08", "agent_09", "agent_10", "agent_11",
    "agent_12", "agent_13", "agent_14", "agent_15",
};

fn benchSwarm(allocator: std.mem.Allocator, io: std.Io) !void {
    var swarm = zaibase.Swarm.init(allocator);
    defer swarm.deinit();
    swarm.strategy = .fan_out;
    swarm.parallel = true;
    swarm.max_concurrency = 4;

    var agents: [bench_roles.len]BenchAgent = undefined;
    for (bench_roles, 0..) |role, index| {
        agents[index] = .{ .role = role, .reply = "benchmark output" };
        try swarm.register(agents[index].agent());
    }

    const started = nowNs(io);
    var result = try swarm.run(.{
        .id = "bench.swarm",
        .instruction = "fan out",
    });
    defer result.deinit(allocator);
    const elapsed = nowNs(io) - started;
    if (result.outputs.len != bench_roles.len) return error.BenchmarkIncomplete;

    const agents_per_sec = @as(f64, @floatFromInt(bench_roles.len)) * 1_000_000_000.0 / @as(f64, @floatFromInt(@max(elapsed, 1)));
    const extra = try std.fmt.allocPrint(allocator, " ({d:.0} agents/s)", .{agents_per_sec});
    defer allocator.free(extra);
    try printElapsed(io, "swarm fan_out 16 agents (max_concurrency=4)", elapsed, extra);
}

fn benchRag(allocator: std.mem.Allocator, io: std.Io) !void {
    var embedder = try zaibase.HashingEmbeddingProvider.init(allocator, 64);
    defer embedder.deinit();
    var raw_store = zaibase.InMemoryVectorStore.init(allocator);
    defer raw_store.deinit();
    var pipeline = zaibase.RagPipeline.init(
        allocator,
        embedder.provider(),
        raw_store.store(),
        .{ .max_chars = 96, .overlap = 16 },
    );

    const doc_text =
        "Zig is a systems programming language focused on memory safety, comptime and explicit allocators. " ++
        "Agents coordinate through swarms, workflows and checkpointed memory.";
    const started = nowNs(io);
    for (0..32) |index| {
        const id = try std.fmt.allocPrint(allocator, "doc-{d}", .{index});
        defer allocator.free(id);
        _ = try pipeline.indexDocument(id, doc_text);
    }
    const index_ns = nowNs(io) - started;

    const query_started = nowNs(io);
    for (0..16) |_| {
        const hits = try pipeline.query("swarm memory safety", 3);
        zaibase.RagPipeline.freeHits(allocator, hits);
    }
    const query_ns = nowNs(io) - query_started;

    try printElapsed(io, "rag index 32 documents", index_ns, "");
    try printElapsed(io, "rag query x16 (top 3)", query_ns, "");
}

fn benchLogging(allocator: std.mem.Allocator, io: std.Io) !void {
    var sink = zaibase.MemorySink.init(allocator, 5000);
    defer sink.deinit();
    var logger = zaibase.Logger.init(sink.asLogSink(), .info);
    defer logger.deinit();

    const started = nowNs(io);
    for (0..5000) |index| {
        logger.info("benchmark record", &.{
            zaibase.LogField.uint("index", index),
        });
    }
    const elapsed = nowNs(io) - started;
    try printElapsed(io, "logging 5000 records to memory sink", elapsed, "");
}

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();

    try benchSwarm(allocator, io);
    try benchRag(allocator, io);
    try benchLogging(allocator, io);
}
