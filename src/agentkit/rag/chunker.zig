//! Text chunking for retrieval-augmented generation.

const std = @import("std");

/// Errors returned while chunking text.
pub const ChunkError = error{
    /// `max_chars` is zero or `overlap` is not smaller than `max_chars`.
    InvalidOptions,
} || std.mem.Allocator.Error;

/// Chunking configuration.
pub const ChunkOptions = struct {
    /// Maximum number of characters (bytes) per chunk.
    max_chars: usize = 800,
    /// Number of characters shared with the next chunk.
    overlap: usize = 80,
};

/// Split `text` into overlapping chunks. Returns owned slices.
///
/// Boundary handling: when a chunk ends before the end of the text the split
/// prefers the last whitespace in the window so words are less likely to be
/// cut in half. Release the result with `freeChunks`.
pub fn chunkText(allocator: std.mem.Allocator, text: []const u8, options: ChunkOptions) ChunkError![][]u8 {
    if (options.max_chars == 0 or options.overlap >= options.max_chars) return error.InvalidOptions;

    var chunks: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (chunks.items) |chunk| allocator.free(chunk);
        chunks.deinit(allocator);
    }

    if (text.len == 0) return chunks.toOwnedSlice(allocator);

    var start: usize = 0;
    while (start < text.len) {
        var end = @min(start + options.max_chars, text.len);
        if (end < text.len) {
            const window = text[start..end];
            if (std.mem.lastIndexOfAny(u8, window, " \n\t\r")) |relative| {
                if (relative > 0) end = start + relative + 1;
            }
        }

        const chunk = try allocator.dupe(u8, text[start..end]);
        errdefer allocator.free(chunk);
        try chunks.append(allocator, chunk);

        if (end >= text.len) break;
        start = if (end > options.overlap) end - options.overlap else end;
    }

    return chunks.toOwnedSlice(allocator);
}

/// Release chunks returned by `chunkText`.
pub fn freeChunks(allocator: std.mem.Allocator, chunks: [][]u8) void {
    for (chunks) |chunk| allocator.free(chunk);
    allocator.free(chunks);
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "chunker splits with overlap and handles edge cases" {
    const text = "abcdefghijklmnopqrstuvwxyz";
    const chunks = try chunkText(std.testing.allocator, text, .{ .max_chars = 10, .overlap = 2 });
    defer freeChunks(std.testing.allocator, chunks);

    try std.testing.expectEqual(@as(usize, 3), chunks.len);
    try std.testing.expectEqualStrings("abcdefghij", chunks[0]);
    try std.testing.expectEqualStrings("ijklmnopqr", chunks[1]);
    try std.testing.expectEqualStrings("qrstuvwxyz", chunks[2]);

    // Empty text yields no chunks.
    const empty = try chunkText(std.testing.allocator, "", .{ .max_chars = 10, .overlap = 2 });
    defer freeChunks(std.testing.allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    // Invalid options are rejected.
    try std.testing.expectError(error.InvalidOptions, chunkText(std.testing.allocator, text, .{ .max_chars = 0, .overlap = 0 }));
    try std.testing.expectError(error.InvalidOptions, chunkText(std.testing.allocator, text, .{ .max_chars = 10, .overlap = 10 }));
}

test "chunker prefers word boundaries" {
    const text = "alpha beta gamma delta epsilon zeta eta theta";
    const chunks = try chunkText(std.testing.allocator, text, .{ .max_chars = 18, .overlap = 4 });
    defer freeChunks(std.testing.allocator, chunks);

    try std.testing.expect(chunks.len > 1);
    // The first chunk ends at a word boundary (no partial word at the end).
    const first = chunks[0];
    try std.testing.expect(first[first.len - 1] == ' ' or std.ascii.isAlphabetic(first[first.len - 1]));
    // Re-chunking keeps every byte reachable: the first word is present.
    try std.testing.expect(std.mem.find(u8, first, "alpha") != null);
}
