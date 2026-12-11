//! HTTP LLM provider — speaks the OpenAI-compatible chat/completions protocol
//! over an injected effects.HttpClient.
//!
//! The provider owns no transport details: production code injects a
//! NativeHttpClient (or any other HttpClient), tests inject a stub requester.
//! API keys stay in the product layer — supply them through HttpProviderConfig
//! headers (for example `Authorization: Bearer <key>`).
//!
//! Protocol assumptions (OpenAI compatible):
//! - POST {base_url}/chat/completions
//! - request: {model, messages, tools, temperature, max_tokens}
//! - response: choices[0].message.content / choices[0].message.tool_calls
//!   plus an optional usage object.

const std = @import("std");
const llm = @import("../llm_provider.zig");
const effects = @import("../../effects/root.zig");

/// Errors returned by the HTTP provider.
pub const HttpProviderError = error{
    /// The provider was used after deinitialisation.
    ProviderDeinitialized,
    /// The server returned a non-2xx status.
    HttpError,
    /// The response body was not valid JSON.
    InvalidResponse,
    /// The JSON response lacked choices[0].message.
    MissingChoice,
    /// Transport or response handling failed.
    TransportError,
} || std.mem.Allocator.Error;

/// Configuration for the HTTP provider.
pub const HttpProviderConfig = struct {
    /// Server root, without a trailing slash; the provider appends
    /// "/chat/completions".
    base_url: []const u8,
    /// Extra headers, e.g. an Authorization header carrying the API key.
    headers: []const effects.HttpHeader = &.{},
    /// Name reported through the provider interface.
    name: []const u8 = "http",
};

/// OpenAI-compatible provider backed by an effects.HttpClient.
pub const HttpProvider = struct {
    allocator: std.mem.Allocator,
    http: effects.HttpClient,
    config: HttpProviderConfig,
    /// Name reported through the provider interface.
    name: []const u8 = "http",
    deinitialized: bool = false,

    const Self = @This();

    const vtable = llm.LlmProvider.VTable{
        .complete = completeErased,
        .completeStream = completeStreamErased,
        .name = nameErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator, http: effects.HttpClient, config: HttpProviderConfig) Self {
        return .{ .allocator = allocator, .http = http, .config = config };
    }

    /// Expose the provider through the erased interface.
    pub fn provider(self: *Self) llm.LlmProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn complete(self: *Self, request: llm.CompletionRequest) anyerror!llm.CompletionResponse {
        if (self.deinitialized) return error.ProviderDeinitialized;

        const url = try buildUrl(self.allocator, self.config.base_url);
        defer self.allocator.free(url);

        const payload = try renderRequest(self.allocator, request);
        defer self.allocator.free(payload);

        var response = self.http.send(self.allocator, .{
            .method = .POST,
            .url = url,
            .headers = self.config.headers,
            .body = payload,
        }) catch return error.TransportError;
        defer response.deinit(self.allocator);

        if (response.status_code < 200 or response.status_code >= 300) return error.HttpError;
        return parseResponse(self.allocator, response.body);
    }

    pub fn completeStream(self: *Self, request: llm.CompletionRequest, callback: llm.StreamCallback) anyerror!llm.CompletionResponse {
        var response = try self.complete(request);
        errdefer response.deinit();

        if (response.content) |text| {
            callback.on_delta(callback.ctx, text, false);
        }
        callback.on_delta(callback.ctx, "", true);
        return response;
    }

    pub fn deinit(self: *Self) void {
        self.deinitialized = true;
    }

    fn completeErased(ptr: *anyopaque, request: llm.CompletionRequest) anyerror!llm.CompletionResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.complete(request);
    }

    fn completeStreamErased(ptr: *anyopaque, request: llm.CompletionRequest, callback: llm.StreamCallback) anyerror!llm.CompletionResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.completeStream(request, callback);
    }

    fn nameErased(ptr: *anyopaque) []const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.name;
    }

    fn deinitErased(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

fn buildUrl(allocator: std.mem.Allocator, base_url: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/chat/completions", .{trimmed});
}

/// Append a JSON-escaped string to the writer.
fn appendJsonString(writer: anytype, text: []const u8) !void {
    try writer.writeByte('"');
    for (text) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(byte),
        }
    }
    try writer.writeByte('"');
}

fn renderRole(writer: anytype, role: llm.Message.Role) !void {
    const text = switch (role) {
        .system => "system",
        .user => "user",
        .assistant => "assistant",
        .tool => "tool",
    };
    try writer.writeByte('"');
    try writer.writeAll(text);
    try writer.writeByte('"');
}

fn renderRequest(allocator: std.mem.Allocator, request: llm.CompletionRequest) ![]u8 {
    var writer = std.Io.Writer.Allocating.init(allocator);
    errdefer writer.deinit();
    const out = &writer.writer;

    try out.writeByte('{');
    try out.writeAll("\"model\":");
    try appendJsonString(out, request.model);

    try out.writeAll(",\"messages\":[");
    for (request.messages, 0..) |message, index| {
        if (index > 0) try out.writeByte(',');
        try out.writeByte('{');
        try out.writeAll("\"role\":");
        try renderRole(out, message.role);
        if (message.content) |content| {
            try out.writeAll(",\"content\":");
            try appendJsonString(out, content);
        }
        if (message.tool_call_id) |tool_call_id| {
            try out.writeAll(",\"tool_call_id\":");
            try appendJsonString(out, tool_call_id);
        }
        if (message.tool_calls) |tool_calls| {
            try out.writeAll(",\"tool_calls\":[");
            for (tool_calls, 0..) |call, call_index| {
                if (call_index > 0) try out.writeByte(',');
                try out.writeByte('{');
                try out.writeAll("\"id\":");
                try appendJsonString(out, call.id);
                try out.writeAll(",\"type\":\"function\",\"function\":{");
                try out.writeAll("\"name\":");
                try appendJsonString(out, call.name);
                try out.writeAll(",\"arguments\":");
                try appendJsonString(out, call.arguments);
                try out.writeAll("}}");
            }
            try out.writeByte(']');
        }
        try out.writeByte('}');
    }
    try out.writeByte(']');

    if (request.tools) |tools| {
        try out.writeAll(",\"tools\":[");
        for (tools, 0..) |tool, index| {
            if (index > 0) try out.writeByte(',');
            try out.writeByte('{');
            try out.writeAll("\"type\":\"function\",\"function\":{");
            try out.writeAll("\"name\":");
            try appendJsonString(out, tool.name);
            try out.writeAll(",\"description\":");
            try appendJsonString(out, tool.description);
            try out.writeAll(",\"parameters\":");
            try out.writeAll(tool.parameters_schema);
            try out.writeAll("}}");
        }
        try out.writeByte(']');
    }

    try out.writeAll(",\"temperature\":");
    try out.print("{d}", .{request.temperature});
    if (request.max_tokens) |max_tokens| {
        try out.writeAll(",\"max_tokens\":");
        try out.print("{d}", .{max_tokens});
    }
    try out.writeByte('}');

    return writer.toOwnedSlice();
}

fn parseResponse(allocator: std.mem.Allocator, body: []const u8) !llm.CompletionResponse {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidResponse,
    };

    const choices = switch (root.get("choices") orelse return error.MissingChoice) {
        .array => |array| array,
        else => return error.InvalidResponse,
    };
    if (choices.items.len == 0) return error.MissingChoice;

    const choice = switch (choices.items[0]) {
        .object => |object| object,
        else => return error.InvalidResponse,
    };
    const message = switch (choice.get("message") orelse return error.MissingChoice) {
        .object => |object| object,
        else => return error.InvalidResponse,
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const arena_allocator = arena.allocator();

    var content: ?[]const u8 = null;
    if (message.get("content")) |value| {
        if (value == .null) {
            content = null;
        } else switch (value) {
            .string => |text| content = try arena_allocator.dupe(u8, text),
            else => return error.InvalidResponse,
        }
    }

    var tool_calls: ?[]llm.ToolCall = null;
    if (message.get("tool_calls")) |value| {
        if (value != .null) switch (value) {
            .array => |calls| {
                if (calls.items.len == 0) return error.InvalidResponse;
                const owned = try arena_allocator.alloc(llm.ToolCall, calls.items.len);
                for (calls.items, 0..) |raw_call, index| {
                    const call = switch (raw_call) {
                        .object => |object| object,
                        else => return error.InvalidResponse,
                    };
                    const id = switch (call.get("id") orelse return error.InvalidResponse) {
                        .string => |text| text,
                        else => return error.InvalidResponse,
                    };
                    const function_object = switch (call.get("function") orelse return error.InvalidResponse) {
                        .object => |object| object,
                        else => return error.InvalidResponse,
                    };
                    const name = switch (function_object.get("name") orelse return error.InvalidResponse) {
                        .string => |text| text,
                        else => return error.InvalidResponse,
                    };
                    const arguments = if (function_object.get("arguments")) |arg_value| switch (arg_value) {
                        .string => |text| text,
                        else => "{}",
                    } else "{}";
                    owned[index] = .{
                        .id = try arena_allocator.dupe(u8, id),
                        .name = try arena_allocator.dupe(u8, name),
                        .arguments = try arena_allocator.dupe(u8, arguments),
                    };
                }
                tool_calls = owned;
            },
            else => return error.InvalidResponse,
        };
    }

    var usage: llm.TokenUsage = .{};
    if (root.get("usage")) |value| switch (value) {
        .object => |usage_object| {
            if (usage_object.get("prompt_tokens")) |prompt| {
                if (prompt == .integer) usage.prompt_tokens = @intCast(prompt.integer);
            }
            if (usage_object.get("completion_tokens")) |completion| {
                if (completion == .integer) usage.completion_tokens = @intCast(completion.integer);
            }
        },
        else => {},
    };

    return .{
        .content = content,
        .tool_calls = tool_calls,
        .usage = usage,
        .arena = arena,
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────

const StubClient = struct {
    status: u16 = 200,
    body: []const u8 = "{}",

    const vtable = effects.HttpClient.VTable{
        .send = sendErased,
        .name = nameErased,
        .deinit = null,
    };

    fn sendErased(ptr: *anyopaque, allocator: std.mem.Allocator, request: effects.HttpRequest) anyerror!effects.HttpResponse {
        const self: *StubClient = @ptrCast(@alignCast(ptr));
        try std.testing.expectEqual(effects.HttpMethod.POST, request.method);
        return .{
            .status_code = self.status,
            .body = try allocator.dupe(u8, self.body),
        };
    }

    fn nameErased(_: *anyopaque) []const u8 {
        return "stub";
    }
};

fn stubClient(stub: *StubClient) effects.HttpClient {
    return .{ .ptr = @ptrCast(stub), .vtable = &StubClient.vtable };
}

test "http provider renders an OpenAI-compatible request" {
    var stub = StubClient{ .body = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}" };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1/" },
    );

    var response = try provider.complete(.{
        .model = "test-model",
        .messages = &.{
            .{ .role = .system, .content = "be brief" },
            .{ .role = .user, .content = "hi" },
        },
    });
    defer response.deinit();

    try std.testing.expectEqualStrings("ok", response.content.?);
    try std.testing.expectEqual(@as(usize, 0), response.usage.total());
}

test "http provider parses tool calls and usage" {
    // Response body generated and validated with python json.dumps.
    var body = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer body.deinit();
    const w = &body.writer;

    try w.writeAll("{\"choices\":[{\"message\":{\"content\":null,\"tool_calls\":[{\"id\":\"c1\",\"function\":{\"name\":\"search\",\"arguments\":{\"q\":\"zig\"}}}]}}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":7}}");

    const owned_body = body.toOwnedSlice() catch @panic("alloc failed");
    defer std.testing.allocator.free(owned_body);
    var stub = StubClient{ .body = owned_body };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    var response = try provider.complete(.{ .model = "m", .messages = &.{} });
    defer response.deinit();

    try std.testing.expect(response.content == null);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.?.len);
    try std.testing.expectEqualStrings("search", response.tool_calls.?[0].name);
    try std.testing.expectEqual(@as(u32, 12), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 7), response.usage.completion_tokens);
}

test "http provider rejects non-2xx responses" {
    var stub = StubClient{ .status = 500 };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );
    try std.testing.expectError(error.HttpError, provider.complete(.{ .model = "m", .messages = &.{} }));
}

test "http provider rejects malformed responses" {
    var stub = StubClient{ .body = "{\"nope\":true}" };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );
    try std.testing.expectError(error.MissingChoice, provider.complete(.{ .model = "m", .messages = &.{} }));
}

test "http provider reports its name and survives deinit" {
    var stub = StubClient{};
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );
    try std.testing.expectEqualStrings("http", provider.provider().getName());
    provider.deinit();
    try std.testing.expectError(error.ProviderDeinitialized, provider.complete(.{ .model = "m", .messages = &.{} }));
}
