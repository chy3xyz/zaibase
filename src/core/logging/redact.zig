//! Field-level redaction policies for sensitive data.

const std = @import("std");

/// Controls how sensitive field values are rendered in log output.
pub const RedactMode = enum {
    /// Show the full value.
    none,
    /// Replace the entire value with `[REDACTED]`.
    full,
    /// Show only the first N characters, mask the rest.
    partial_prefix,
    /// Redact fields marked sensitive *and* fields whose key looks like a secret.
    strict,

    /// Number of leading characters kept visible in `partial_prefix` mode.
    pub const default_visible_prefix: usize = 4;
    /// Mask appended to the visible prefix in `partial_prefix` mode.
    pub const mask: []const u8 = "****";
    /// Placeholder written in place of a fully redacted value.
    pub const placeholder: []const u8 = "[REDACTED]";

    /// Apply redaction to a string value.
    ///
    /// `buf` is scratch space for modes that compose output. The returned slice
    /// points either into `value` (unredacted), into `buf` (partial mask), or
    /// at the static `placeholder`.
    pub fn apply(self: RedactMode, value: []const u8, buf: []u8, visible_prefix: usize) []const u8 {
        return switch (self) {
            .none => value,
            .full, .strict => placeholder,
            .partial_prefix => blk: {
                const prefix_len = @min(visible_prefix, value.len);
                const needed = prefix_len + mask.len;
                if (buf.len < needed) break :blk placeholder;
                @memcpy(buf[0..prefix_len], value[0..prefix_len]);
                @memcpy(buf[prefix_len..needed], mask);
                break :blk buf[0..needed];
            },
        };
    }

    /// Whether a field key looks like it carries a secret.
    ///
    /// Matching is segment based ("api_key", "user.password", "auth-token") so
    /// unrelated names such as "token_count" are not mistaken for secrets.
    pub fn looksSensitiveKey(key: []const u8) bool {
        var start: usize = 0;
        var index: usize = 0;
        var trailing_start: usize = 0;
        var trailing_len: usize = 0;

        while (index <= key.len) : (index += 1) {
            if (index == key.len or isSeparator(key[index])) {
                if (index > start) {
                    const segment = key[start..index];
                    if (isStronglySensitive(segment)) return true;
                    trailing_start = start;
                    trailing_len = segment.len;
                }
                start = index + 1;
            }
        }

        if (trailing_len > 0 and isTrailingSensitive(key[trailing_start .. trailing_start + trailing_len])) return true;
        return compactedIsSensitive(key);
    }

    fn isSeparator(ch: u8) bool {
        return ch == '_' or ch == '.' or ch == '-';
    }

    /// Secret words that are sensitive wherever they appear in a key.
    fn isStronglySensitive(segment: []const u8) bool {
        const keywords = [_][]const u8{
            "password", "passwd", "secret", "credential", "credentials",
        };
        for (keywords) |keyword| {
            if (equalsIgnoreCase(segment, keyword)) return true;
        }
        return false;
    }

    /// Secret words that are sensitive as the last segment of a key.
    fn isTrailingSensitive(segment: []const u8) bool {
        const keywords = [_][]const u8{
            "password",      "passwd",     "secret",      "token", "apikey",
            "authorization", "credential", "credentials", "auth",
        };
        for (keywords) |keyword| {
            if (equalsIgnoreCase(segment, keyword)) return true;
        }
        return false;
    }

    /// Matches keys whose separators were stripped, e.g. "api_key" -> "apikey".
    fn compactedIsSensitive(key: []const u8) bool {
        var buffer: [64]u8 = undefined;
        var length: usize = 0;
        for (key) |ch| {
            if (isSeparator(ch)) continue;
            if (length == buffer.len) return false;
            buffer[length] = ch;
            length += 1;
        }
        const compacted = buffer[0..length];
        const keywords = [_][]const u8{
            "apikey",      "accesskey",    "privatekey",   "secretkey",
            "accesstoken", "refreshtoken", "clientsecret", "apisecret",
        };
        for (keywords) |keyword| {
            if (equalsIgnoreCase(compacted, keyword)) return true;
        }
        return false;
    }

    fn equalsIgnoreCase(left: []const u8, right: []const u8) bool {
        if (left.len != right.len) return false;
        for (left, right) |l, r| {
            if (std.ascii.toLower(l) != std.ascii.toLower(r)) return false;
        }
        return true;
    }
};

test "redact mode none keeps the value untouched" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("secret", RedactMode.none.apply("secret", &buffer, 4));
}

test "redact mode full replaces the value" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("[REDACTED]", RedactMode.full.apply("secret", &buffer, 4));
    try std.testing.expectEqualStrings("[REDACTED]", RedactMode.strict.apply("secret", &buffer, 4));
}

test "redact mode partial_prefix masks the tail" {
    var buffer: [32]u8 = undefined;
    const masked = RedactMode.partial_prefix.apply("sk-abcdef", &buffer, 3);
    try std.testing.expectEqualStrings("sk-****", masked);
}

test "redact mode partial_prefix falls back when the buffer is too small" {
    var buffer: [2]u8 = undefined;
    const masked = RedactMode.partial_prefix.apply("sk-abcdef", &buffer, 3);
    try std.testing.expectEqualStrings("[REDACTED]", masked);
}

test "sensitive key detection is segment based" {
    try std.testing.expect(RedactMode.looksSensitiveKey("api_key"));
    try std.testing.expect(RedactMode.looksSensitiveKey("user.password"));
    try std.testing.expect(RedactMode.looksSensitiveKey("access-token"));
    try std.testing.expect(RedactMode.looksSensitiveKey("client_secret"));
    try std.testing.expect(RedactMode.looksSensitiveKey("refreshToken"));
    try std.testing.expect(!RedactMode.looksSensitiveKey("token_count"));
    try std.testing.expect(!RedactMode.looksSensitiveKey("method"));
    try std.testing.expect(!RedactMode.looksSensitiveKey("duration_ms"));
}
