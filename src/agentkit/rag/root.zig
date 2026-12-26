//! RAG substrate: embedding providers, vector store, chunker and pipeline.

const std = @import("std");

pub const MODULE_NAME = "agentkit.rag";

pub const embedding = @import("embedding.zig");
pub const vector_store = @import("vector_store.zig");
pub const chunker = @import("chunker.zig");
pub const pipeline = @import("pipeline.zig");

pub const Embedding = embedding.Embedding;
pub const EmbeddingProvider = embedding.EmbeddingProvider;
pub const EmbeddingError = embedding.EmbeddingError;
pub const HashingEmbeddingProvider = embedding.HashingEmbeddingProvider;
pub const HttpEmbeddingProvider = embedding.HttpEmbeddingProvider;
pub const HttpEmbeddingConfig = embedding.HttpEmbeddingConfig;
pub const freeEmbeddings = embedding.freeEmbeddings;

pub const VectorStore = vector_store.VectorStore;
pub const VectorRecord = vector_store.VectorRecord;
pub const VectorHit = vector_store.VectorHit;
pub const VectorStoreError = vector_store.VectorStoreError;
pub const VectorStoreSnapshotError = vector_store.VectorStoreSnapshotError;
pub const InMemoryVectorStore = vector_store.InMemoryVectorStore;
pub const freeHits = vector_store.freeHits;

pub const ChunkOptions = chunker.ChunkOptions;
pub const ChunkError = chunker.ChunkError;
pub const chunkText = chunker.chunkText;
pub const freeChunks = chunker.freeChunks;

pub const RagPipeline = pipeline.RagPipeline;
pub const RagError = pipeline.RagError;

test {
    std.testing.refAllDecls(@This());
}
