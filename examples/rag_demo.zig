//! Demonstrates the RAG substrate: index a few documents with the offline
//! hashing embedder and retrieve the closest chunks for a query.

const std = @import("std");
const zaibase = @import("zaibase");

fn writeLine(io: std.Io, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();

    var embedder = try zaibase.HashingEmbeddingProvider.init(allocator, 64);
    defer embedder.deinit();
    var raw_store = zaibase.InMemoryVectorStore.init(allocator);
    defer raw_store.deinit();

    var pipeline = zaibase.RagPipeline.init(
        allocator,
        embedder.provider(),
        raw_store.store(),
        .{ .max_chars = 120, .overlap = 16 },
    );

    const documents = [_]struct { id: []const u8, text: []const u8 }{
        .{ .id = "zig", .text = "Zig is a systems programming language focused on memory safety, comptime and explicit allocators." },
        .{ .id = "python", .text = "Python is widely used for data science, pandas notebooks and machine learning." },
        .{ .id = "weather", .text = "Tomorrow the weather forecast predicts heavy rain and strong wind." },
    };

    for (documents) |doc| {
        const chunks = try pipeline.indexDocument(doc.id, doc.text);
        try writeLine(io, "indexed ");
        try writeLine(io, doc.id);
        const summary = try std.fmt.allocPrint(allocator, ": {d} chunk(s)\n", .{chunks});
        defer allocator.free(summary);
        try writeLine(io, summary);
    }

    const hits = try pipeline.query("zig memory safety", 2);
    defer zaibase.RagPipeline.freeHits(allocator, hits);

    for (hits) |hit| {
        const line = try std.fmt.allocPrint(allocator, "hit {s} score={d:.3}\n", .{ hit.id, hit.score });
        defer allocator.free(line);
        try writeLine(io, line);
        try writeLine(io, "  text: ");
        try writeLine(io, hit.text orelse "");
        try writeLine(io, "\n");
    }
    try writeLine(io, "top_hit: ");
    try writeLine(io, if (hits.len > 0) hits[0].id else "none");
    try writeLine(io, "\n");
}
