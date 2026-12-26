//! RAG pipeline — chunk, embed, index and retrieve.
//!
//! The pipeline is deliberately thin: it owns no model and no database. It
//! composes an `EmbeddingProvider` with a `VectorStore` so the product layer
//! can swap either half without touching the orchestration.

const std = @import("std");
const embedding = @import("embedding.zig");
const vector_store = @import("vector_store.zig");
const chunker = @import("chunker.zig");

pub const Embedding = embedding.Embedding;
pub const EmbeddingProvider = embedding.EmbeddingProvider;
pub const VectorStore = vector_store.VectorStore;
pub const VectorRecord = vector_store.VectorRecord;
pub const VectorHit = vector_store.VectorHit;
pub const ChunkOptions = chunker.ChunkOptions;

/// Error set produced by the RAG pipeline.
pub const RagError = embedding.EmbeddingError || vector_store.VectorStoreError || chunker.ChunkError;

/// Composes an embedding provider and a vector store into an index/retrieve
/// pipeline. Both collaborators are borrowed: the caller owns their lifetimes.
pub const RagPipeline = struct {
    allocator: std.mem.Allocator,
    embedder: EmbeddingProvider,
    store: VectorStore,
    chunks: ChunkOptions = .{},

    pub fn init(
        allocator: std.mem.Allocator,
        embedder: EmbeddingProvider,
        store: VectorStore,
        chunks: ChunkOptions,
    ) RagPipeline {
        return .{ .allocator = allocator, .embedder = embedder, .store = store, .chunks = chunks };
    }

    /// Chunk, embed and index a document. Chunk ids are `{doc_id}#{index}`,
    /// so re-indexing the same document replaces its chunks. Returns the
    /// number of chunks indexed.
    pub fn indexDocument(self: *RagPipeline, doc_id: []const u8, text: []const u8) RagError!usize {
        const chunks = try chunker.chunkText(self.allocator, text, self.chunks);
        defer chunker.freeChunks(self.allocator, chunks);
        if (chunks.len == 0) return 0;

        const texts = try self.allocator.alloc([]const u8, chunks.len);
        defer self.allocator.free(texts);
        for (chunks, 0..) |chunk, index| texts[index] = chunk;

        const embeddings = try self.embedder.embed(self.allocator, texts);
        defer embedding.freeEmbeddings(self.allocator, embeddings);

        for (chunks, 0..) |chunk, index| {
            if (embeddings[index].vector.len == 0) return error.DimensionMismatch;
            const chunk_id = try std.fmt.allocPrint(self.allocator, "{s}#{d}", .{ doc_id, index });
            defer self.allocator.free(chunk_id);
            try self.store.upsert(self.allocator, .{
                .id = chunk_id,
                .vector = embeddings[index].vector,
                .text = chunk,
            });
        }
        return chunks.len;
    }

    /// Embed `query_text` and return the `top_k` closest chunks, best first.
    /// Release the result with `freeHits`.
    pub fn query(self: *RagPipeline, query_text: []const u8, top_k: usize) RagError![]VectorHit {
        const texts = [_][]const u8{query_text};
        const embeddings = try self.embedder.embed(self.allocator, &texts);
        defer embedding.freeEmbeddings(self.allocator, embeddings);
        return self.store.search(self.allocator, embeddings[0].vector, top_k);
    }

    pub fn freeHits(allocator: std.mem.Allocator, hits: []VectorHit) void {
        vector_store.freeHits(allocator, hits);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

test "rag pipeline indexes documents and retrieves the closest chunk" {
    var hasher = try embedding.HashingEmbeddingProvider.init(std.testing.allocator, 64);
    defer hasher.deinit();
    var raw_store = vector_store.InMemoryVectorStore.init(std.testing.allocator);
    defer raw_store.deinit();

    var pipeline = RagPipeline.init(
        std.testing.allocator,
        hasher.provider(),
        raw_store.store(),
        .{ .max_chars = 120, .overlap = 10 },
    );

    const zig_doc = "Zig is a programming language with manual memory safety and comptime.";
    const python_doc = "Python is popular for data science, pandas and machine learning notebooks.";
    const weather_doc = "Tomorrow the weather forecast predicts heavy rain and strong wind.";

    try std.testing.expectEqual(@as(usize, 1), try pipeline.indexDocument("zig", zig_doc));
    try std.testing.expectEqual(@as(usize, 1), try pipeline.indexDocument("python", python_doc));
    try std.testing.expectEqual(@as(usize, 1), try pipeline.indexDocument("weather", weather_doc));
    try std.testing.expectEqual(@as(usize, 3), raw_store.count());

    const hits = try pipeline.query("zig memory safety", 2);
    defer RagPipeline.freeHits(std.testing.allocator, hits);

    try std.testing.expectEqual(@as(usize, 2), hits.len);
    try std.testing.expectEqualStrings("zig#0", hits[0].id);
    try std.testing.expect(hits[0].score > hits[1].score);
    try std.testing.expect(std.mem.find(u8, hits[0].text.?, "Zig") != null);

    // Re-indexing the same document replaces its chunks instead of duplicating.
    try std.testing.expectEqual(@as(usize, 1), try pipeline.indexDocument("zig", zig_doc));
    try std.testing.expectEqual(@as(usize, 3), raw_store.count());

    // Long documents produce multiple chunks.
    var long_doc: std.ArrayListUnmanaged(u8) = .empty;
    defer long_doc.deinit(std.testing.allocator);
    try long_doc.appendSlice(std.testing.allocator, "router gateway cache queue service worker client ");
    const unit = "router gateway cache queue service worker client ";
    while (long_doc.items.len < 400) try long_doc.appendSlice(std.testing.allocator, unit);
    const count = try pipeline.indexDocument("many", long_doc.items);
    try std.testing.expect(count > 1);
    try std.testing.expectEqual(@as(usize, 3 + count), raw_store.count());
}

test "rag pipeline reports empty documents and dimension errors" {
    var hasher = try embedding.HashingEmbeddingProvider.init(std.testing.allocator, 8);
    defer hasher.deinit();
    var raw_store = vector_store.InMemoryVectorStore.init(std.testing.allocator);
    defer raw_store.deinit();
    var pipeline = RagPipeline.init(std.testing.allocator, hasher.provider(), raw_store.store(), .{});

    try std.testing.expectEqual(@as(usize, 0), try pipeline.indexDocument("empty", ""));
    const hits = try pipeline.query("anything", 3);
    defer RagPipeline.freeHits(std.testing.allocator, hits);
    try std.testing.expectEqual(@as(usize, 0), hits.len);

    _ = try pipeline.indexDocument("doc", "some text here");

    var bad_pipeline = RagPipeline.init(
        std.testing.allocator,
        hasher.provider(),
        raw_store.store(),
        .{ .max_chars = 0, .overlap = 0 },
    );
    try std.testing.expectError(error.InvalidOptions, bad_pipeline.indexDocument("bad", "x"));
}
