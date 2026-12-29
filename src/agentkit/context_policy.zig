//! Opt-in context compaction for `AgentRuntime`.
//!
//! Long agent runs pay for every tool result and old message on each provider
//! call. This module provides deterministic mechanics to keep that history
//! bounded — truncating oversized tool results and dropping the oldest history
//! when the context window fills — without calling a model or rewriting
//! prompts. Summarizing or offloading to external storage stays in the product
//! layer.

const std = @import("std");
const llm = @import("llm_provider.zig");

pub const Message = llm.Message;

/// Policy controlling how the runtime keeps the model context small.
///
/// Disabled by default: without it the runtime appends every tool result and
/// keeps the full history, calling `on_compress` only as a notification.
pub const ContextCompaction = struct {
    /// Master switch.
    enabled: bool = false,
    /// Cap on the bytes of a single tool result stored in the model-visible
    /// history (0 = unlimited). The full result stays available in
    /// `AgentRunResult.tool_invocations`.
    max_tool_result_bytes: usize = 0,
    /// Tool names whose results are never truncated (for example `read_file`).
    protected_tools: []const []const u8 = &.{},
    /// Minimum number of recent non-system messages kept when old history is
    /// dropped.
    keep_recent_messages: usize = 4,
    /// History trimming stops once the estimated token count falls to
    /// `max_tokens * target_ratio`.
    target_ratio: f32 = 0.5,
    /// Suffix appended to a truncated tool result.
    truncation_marker: []const u8 = "\n...[truncated]",

    /// Whether a tool's result is exempt from truncation.
    pub fn protects(self: ContextCompaction, tool_name: []const u8) bool {
        for (self.protected_tools) |name| {
            if (std.mem.eql(u8, name, tool_name)) return true;
        }
        return false;
    }

    /// Rough token estimate for one message (about 4 characters per token).
    pub fn estimateMessageTokens(message: Message) u32 {
        const len: u32 = if (message.content) |content| @intCast(content.len) else 0;
        return @max(1, (len + 3) / 4);
    }

    /// Rough token estimate for a history (content only, like the runtime's
    /// `ContextWindow` estimate).
    pub fn estimateTokens(messages: []const Message) u32 {
        var total: u32 = 0;
        for (messages) |message| total += estimateMessageTokens(message);
        return total;
    }

    /// Truncate `text` to at most `max_bytes` (on a UTF-8 boundary) and append
    /// `marker`. Returns `null` when no truncation is needed; otherwise the
    /// caller owns the returned slice.
    pub fn truncateText(
        allocator: std.mem.Allocator,
        text: []const u8,
        max_bytes: usize,
        marker: []const u8,
    ) std.mem.Allocator.Error!?[]u8 {
        if (text.len <= max_bytes) return null;
        var cut = max_bytes;
        while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
        const result = try allocator.alloc(u8, cut + marker.len);
        @memcpy(result[0..cut], text[0..cut]);
        @memcpy(result[cut..], marker);
        return result;
    }

    /// Drop the oldest non-system messages until the estimate reaches
    /// `max_tokens * target_ratio` or only `keep_recent_messages` remain.
    ///
    /// Leading system messages and the newest messages are kept. Orphaned
    /// leading `.tool` messages left behind by the cut are dropped as well, so
    /// the remaining history starts at a valid message boundary. Returns true
    /// when at least one message was removed.
    pub fn compactHistory(
        self: ContextCompaction,
        history: *std.ArrayListUnmanaged(Message),
        max_tokens: u32,
    ) bool {
        if (!self.enabled) return false;
        const items = history.items;
        if (items.len == 0) return false;

        var prefix_len: usize = 0;
        while (prefix_len < items.len and items[prefix_len].role == .system) prefix_len += 1;

        const suffix_len = items.len - prefix_len;
        if (suffix_len <= self.keep_recent_messages) return false;

        const max_droppable = suffix_len - self.keep_recent_messages;
        const ratio = std.math.clamp(self.target_ratio, 0.0, 1.0);
        const target: u32 = @intFromFloat(@as(f32, @floatFromInt(max_tokens)) * ratio);

        var remaining: u32 = 0;
        for (items) |message| remaining += estimateMessageTokens(message);
        var drop_count: usize = 0;
        while (drop_count < max_droppable and remaining > target) {
            remaining -= estimateMessageTokens(items[prefix_len + drop_count]);
            drop_count += 1;
        }
        if (drop_count == 0) return false;

        var keep_start = prefix_len + drop_count;
        while (keep_start < items.len and items[keep_start].role == .tool) keep_start += 1;

        const kept_suffix = items[keep_start..];
        const new_len = prefix_len + kept_suffix.len;
        if (new_len == items.len) return false;
        std.mem.copyForwards(Message, items[prefix_len..new_len], kept_suffix);
        history.shrinkRetainingCapacity(new_len);
        return true;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

test "context compaction truncates text on a utf-8 boundary with marker" {
    const input = "abcdef";
    const truncated = (try ContextCompaction.truncateText(std.testing.allocator, input, 3, "...")).?;
    defer std.testing.allocator.free(truncated);
    try std.testing.expectEqualStrings("abc...", truncated);

    // "é" is two bytes; cutting at 1 byte must yield an empty prefix.
    const accented = "éx";
    const cut = (try ContextCompaction.truncateText(std.testing.allocator, accented, 1, "...")).?;
    defer std.testing.allocator.free(cut);
    try std.testing.expectEqualStrings("...", cut);

    try std.testing.expect((try ContextCompaction.truncateText(std.testing.allocator, "abc", 3, "...")) == null);
}

test "context compaction keeps system and recent messages and drops orphan tool messages" {
    const policy = ContextCompaction{
        .enabled = true,
        .keep_recent_messages = 2,
        .target_ratio = 0.0,
    };
    const content = "0123456789012345678901234567890123456789";
    var history: std.ArrayListUnmanaged(Message) = .empty;
    defer history.deinit(std.testing.allocator);
    try history.append(std.testing.allocator, .{ .role = .system, .content = "sys" });
    try history.append(std.testing.allocator, .{ .role = .user, .content = content });
    try history.append(std.testing.allocator, .{ .role = .assistant, .content = content });
    try history.append(std.testing.allocator, .{ .role = .tool, .content = content, .tool_call_id = "c1" });
    try history.append(std.testing.allocator, .{ .role = .user, .content = content });
    try history.append(std.testing.allocator, .{ .role = .assistant, .content = content });

    try std.testing.expect(policy.compactHistory(&history, 1000));
    // system kept, oldest three dropped, recent two kept.
    try std.testing.expectEqual(@as(usize, 3), history.items.len);
    try std.testing.expectEqual(Message.Role.system, history.items[0].role);
    try std.testing.expectEqualStrings(content, history.items[1].content.?);
    try std.testing.expectEqual(Message.Role.assistant, history.items[2].role);
}
