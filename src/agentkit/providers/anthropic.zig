//! Anthropic Messages API provider — speaks the `/v1/messages` protocol over
//! an injected effects.HttpClient.
//!
//! The provider owns no transport details: production code injects a
//! NativeHttpClient (or any other HttpClient), tests inject a stub requester.
//! API keys stay in the product layer — supply them through AnthropicConfig
//! headers (for example `x-api-key: <key>`). The `content-type` and
//! `anthropic-version` headers are added automatically.
//!
//! Protocol assumptions:
//! - POST {base_url}/v1/messages
//! - request: {model, max_tokens, system?, messages, tools?, temperature?, stream?}
//!   - system messages are collected into the top-level `system` string
//!   - assistant messages with tool calls become content blocks (`text`/`tool_use`)
//!   - tool results become `user` messages carrying a `tool_result` block
//! - response: content blocks (`text`, `tool_use`) plus `usage`
//! - streaming: server-sent events (`message_start`, `content_block_start`,
//!   `content_block_delta`, `message_delta`, `message_stop`); text deltas are
//!   forwarded through the callback and tool input deltas are accumulated.
//! - retries: HTTP 429, 5xx and transport failures are retried with
//!   exponential backoff.

const std = @import("std");
const llm = @import("../llm_provider.zig");
const effects = @import("../../effects/root.zig");

/// Errors returned by the Anthropic provider.
pub const AnthropicError = error{
    /// The provider was used after deinitialisation.
    ProviderDeinitialized,
    /// The server returned a non-2xx status.
    HttpError,
    /// The response body was not valid JSON / SSE / Messages protocol.
    InvalidResponse,
    /// Transport or response handling failed.
    TransportError,
    /// The server reported an error event mid-stream.
    ProviderFailure,
} || std.mem.Allocator.Error;

/// Configuration for the Anthropic provider.
pub const AnthropicConfig = struct {
    /// Server root, without a trailing slash; the provider appends "/v1/messages".
    base_url: []const u8 = "https://api.anthropic.com",
    /// Extra headers, e.g. an `x-api-key` header carrying the API key.
    headers: []const effects.HttpHeader = &.{},
    /// Value of the `anthropic-version` header.
    api_version: []const u8 = "2023-06-01",
    /// Name reported through the provider interface.
    name: []const u8 = "anthropic",
    /// `max_tokens` used when the request does not set one (required by the API).
    default_max_tokens: u32 = 1024,
    /// Additional attempts after the first request (0 disables retries).
    retries: u8 = 2,
    /// Delay before the first retry; doubles on every further retry.
    retry_base_delay_ms: u64 = 200,
    /// Upper bound of a single backoff delay.
    retry_max_delay_ms: u64 = 5_000,
    /// Clock used to sleep between attempts; null retries without sleeping.
    clock: ?effects.Clock = null,
};

/// Anthropic Messages API provider backed by an effects.HttpClient.
pub const AnthropicProvider = struct {
    allocator: std.mem.Allocator,
    http: effects.HttpClient,
    config: AnthropicConfig,
    name: []const u8 = "anthropic",
    deinitialized: bool = false,

    const Self = @This();

    const vtable = llm.LlmProvider.VTable{
        .complete = completeErased,
        .completeStream = completeStreamErased,
        .name = nameErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator, http: effects.HttpClient, config: AnthropicConfig) Self {
        return .{ .allocator = allocator, .http = http, .config = config, .name = config.name };
    }

    /// Expose the provider through the erased interface.
    pub fn provider(self: *Self) llm.LlmProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn complete(self: *Self, request: llm.CompletionRequest) AnthropicError!llm.CompletionResponse {
        if (self.deinitialized) return error.ProviderDeinitialized;

        const payload = try renderRequest(self.allocator, request, self.config.default_max_tokens);
        defer self.allocator.free(payload);

        var response = try self.post(payload);
        defer response.deinit(self.allocator);

        return parseResponse(self.allocator, response.body);
    }

    /// Complete a request as a server-sent event stream.
    ///
    /// When the injected `HttpClient` supports streaming (`send_stream`),
    /// chunks are parsed as they arrive and `callback.on_delta` fires before
    /// the response finishes. Buffered clients still work: their body is
    /// delivered as one chunk. An Anthropic `error` event aborts the stream
    /// and surfaces `error.ProviderFailure`.
    pub fn completeStream(self: *Self, request: llm.CompletionRequest, callback: llm.StreamCallback) AnthropicError!llm.CompletionResponse {
        if (self.deinitialized) return error.ProviderDeinitialized;

        var stream_request = request;
        stream_request.stream = true;

        const payload = try renderRequest(self.allocator, stream_request, self.config.default_max_tokens);
        defer self.allocator.free(payload);

        const url = try buildUrl(self.allocator, self.config.base_url);
        defer self.allocator.free(url);

        var headers = try self.requestHeaders(self.allocator);
        defer headers.deinit(self.allocator);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const max_retries: u32 = self.config.retries;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            _ = arena.reset(.retain_capacity);

            var session = StreamSession.init(arena.allocator(), callback);
            const status = self.http.sendStream(self.allocator, .{
                .method = .POST,
                .url = url,
                .headers = headers.items,
                .body = payload,
            }, session.sink()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamAborted => {
                    if (session.failure) |failure| return failure;
                    return error.TransportError;
                },
                error.TransportError => {
                    // Retry only when nothing was handed to the caller yet;
                    // replaying after a delivered delta would duplicate text.
                    if (!session.received_any and attempt < max_retries) {
                        self.waitBeforeRetry(attempt);
                        continue;
                    }
                    return error.TransportError;
                },
            };

            const status_code = status.status_code;
            if (status_code < 200 or status_code >= 300) {
                const transient = status_code == 429 or status_code >= 500;
                if (transient and attempt < max_retries) {
                    self.waitBeforeRetry(attempt);
                    continue;
                }
                return error.HttpError;
            }

            const parts = try session.finish();
            return .{
                .content = parts.content,
                .tool_calls = parts.tool_calls,
                .usage = parts.usage,
                .arena = arena,
            };
        }
    }

    pub fn deinit(self: *Self) void {
        self.deinitialized = true;
    }

    /// POST the payload to `/v1/messages`, retrying transient failures.
    fn post(self: *Self, payload: []const u8) AnthropicError!effects.HttpResponse {
        const url = try buildUrl(self.allocator, self.config.base_url);
        defer self.allocator.free(url);

        var headers = try self.requestHeaders(self.allocator);
        defer headers.deinit(self.allocator);

        const request: effects.HttpRequest = .{
            .method = .POST,
            .url = url,
            .headers = headers.items,
            .body = payload,
        };

        const max_retries: u32 = self.config.retries;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const response = self.http.send(self.allocator, request) catch {
                if (attempt < max_retries) {
                    self.waitBeforeRetry(attempt);
                    continue;
                }
                return error.TransportError;
            };
            if (response.status_code >= 200 and response.status_code < 300) return response;

            var failed = response;
            const status = failed.status_code;
            failed.deinit(self.allocator);

            const transient = status == 429 or status >= 500;
            if (transient and attempt < max_retries) {
                self.waitBeforeRetry(attempt);
                continue;
            }
            return error.HttpError;
        }
    }

    /// Headers shared by buffered and streaming requests: caller headers plus
    /// the JSON content type and Anthropic API version.
    fn requestHeaders(self: *Self, allocator: std.mem.Allocator) std.mem.Allocator.Error!std.ArrayListUnmanaged(effects.HttpHeader) {
        var headers: std.ArrayListUnmanaged(effects.HttpHeader) = .empty;
        errdefer headers.deinit(allocator);
        try headers.appendSlice(allocator, self.config.headers);
        try headers.appendSlice(allocator, &[_]effects.HttpHeader{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "anthropic-version", .value = self.config.api_version },
        });
        return headers;
    }

    fn waitBeforeRetry(self: *Self, attempt: u32) void {
        const delay = retryDelayMs(self.config, attempt);
        if (delay == 0) return;
        if (self.config.clock) |clock| clock.sleepMs(delay);
    }

    fn completeErased(ptr: *anyopaque, request: llm.CompletionRequest) llm.ProviderError!llm.CompletionResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.complete(request);
    }

    fn completeStreamErased(ptr: *anyopaque, request: llm.CompletionRequest, callback: llm.StreamCallback) llm.ProviderError!llm.CompletionResponse {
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

fn retryDelayMs(config: AnthropicConfig, attempt: u32) u64 {
    if (config.retry_base_delay_ms == 0) return 0;
    const max = if (config.retry_max_delay_ms == 0) config.retry_base_delay_ms else config.retry_max_delay_ms;
    var delay = config.retry_base_delay_ms;
    var i: u32 = 0;
    while (i < attempt and delay < max) : (i += 1) {
        if (delay > max / 2) {
            delay = max;
            break;
        }
        delay *= 2;
    }
    return @min(delay, max);
}

fn buildUrl(allocator: std.mem.Allocator, base_url: []const u8) std.mem.Allocator.Error![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/v1/messages", .{trimmed});
}

fn appendJsonString(buffer: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!void {
    try buffer.print(allocator, "{f}", .{std.json.fmt(text, .{})});
}

fn appendAnthropicMessage(buffer: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, message: llm.Message) std.mem.Allocator.Error!void {
    switch (message.role) {
        .system => {},
        .user => {
            try buffer.appendSlice(allocator, "{\"role\":\"user\",\"content\":");
            try appendJsonString(buffer, allocator, message.content orelse "");
            try buffer.append(allocator, '}');
        },
        .assistant => {
            const calls = message.tool_calls orelse &[_]llm.ToolCall{};
            if (calls.len == 0) {
                try buffer.appendSlice(allocator, "{\"role\":\"assistant\",\"content\":");
                try appendJsonString(buffer, allocator, message.content orelse "");
                try buffer.append(allocator, '}');
                return;
            }
            try buffer.appendSlice(allocator, "{\"role\":\"assistant\",\"content\":[");
            var emitted: usize = 0;
            if (message.content) |content| {
                if (content.len > 0) {
                    try buffer.appendSlice(allocator, "{\"type\":\"text\",\"text\":");
                    try appendJsonString(buffer, allocator, content);
                    try buffer.append(allocator, '}');
                    emitted += 1;
                }
            }
            for (calls) |call| {
                if (emitted > 0) try buffer.append(allocator, ',');
                emitted += 1;
                try buffer.appendSlice(allocator, "{\"type\":\"tool_use\",\"id\":");
                try appendJsonString(buffer, allocator, call.id);
                try buffer.appendSlice(allocator, ",\"name\":");
                try appendJsonString(buffer, allocator, call.name);
                try buffer.appendSlice(allocator, ",\"input\":");
                const args = std.mem.trim(u8, call.arguments, " \t\r\n");
                if (args.len > 0) {
                    try buffer.appendSlice(allocator, args);
                } else {
                    try buffer.appendSlice(allocator, "{}");
                }
                try buffer.append(allocator, '}');
            }
            try buffer.appendSlice(allocator, "]}");
        },
        .tool => {
            const tool_use_id = message.tool_call_id orelse "";
            try buffer.appendSlice(allocator, "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":");
            try appendJsonString(buffer, allocator, tool_use_id);
            try buffer.appendSlice(allocator, ",\"content\":");
            try appendJsonString(buffer, allocator, message.content orelse "");
            try buffer.appendSlice(allocator, "}]}");
        },
    }
}

fn renderRequest(allocator: std.mem.Allocator, request: llm.CompletionRequest, default_max_tokens: u32) std.mem.Allocator.Error![]u8 {
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(allocator);

    var system_buffer: std.ArrayListUnmanaged(u8) = .empty;
    defer system_buffer.deinit(allocator);
    for (request.messages) |message| {
        if (message.role != .system) continue;
        const content = message.content orelse continue;
        if (content.len == 0) continue;
        if (system_buffer.items.len > 0) try system_buffer.appendSlice(allocator, "\n\n");
        try system_buffer.appendSlice(allocator, content);
    }

    try buffer.appendSlice(allocator, "{\"model\":");
    try appendJsonString(&buffer, allocator, request.model);
    try buffer.appendSlice(allocator, ",\"max_tokens\":");
    try buffer.print(allocator, "{d}", .{request.max_tokens orelse default_max_tokens});
    if (system_buffer.items.len > 0) {
        try buffer.appendSlice(allocator, ",\"system\":");
        try appendJsonString(&buffer, allocator, system_buffer.items);
    }

    try buffer.appendSlice(allocator, ",\"messages\":[");
    var emitted_messages: usize = 0;
    for (request.messages) |message| {
        if (message.role == .system) continue;
        if (emitted_messages > 0) try buffer.append(allocator, ',');
        emitted_messages += 1;
        try appendAnthropicMessage(&buffer, allocator, message);
    }
    try buffer.append(allocator, ']');

    if (request.tools) |tools| {
        try buffer.appendSlice(allocator, ",\"tools\":[");
        for (tools, 0..) |tool, index| {
            if (index > 0) try buffer.append(allocator, ',');
            try buffer.append(allocator, '{');
            try buffer.appendSlice(allocator, "\"name\":");
            try appendJsonString(&buffer, allocator, tool.name);
            try buffer.appendSlice(allocator, ",\"description\":");
            try appendJsonString(&buffer, allocator, tool.description);
            try buffer.appendSlice(allocator, ",\"input_schema\":");
            if (tool.parameters_schema.len > 0) {
                try buffer.appendSlice(allocator, tool.parameters_schema);
            } else {
                try buffer.appendSlice(allocator, "{}");
            }
            try buffer.append(allocator, '}');
        }
        try buffer.append(allocator, ']');
    }

    try buffer.appendSlice(allocator, ",\"temperature\":");
    try buffer.print(allocator, "{d}", .{request.temperature});
    if (request.stream) {
        try buffer.appendSlice(allocator, ",\"stream\":true");
    }
    try buffer.append(allocator, '}');

    return buffer.toOwnedSlice(allocator);
}

fn parseJsonBody(allocator: std.mem.Allocator, body: []const u8) AnthropicError!std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
}

fn jsonValueToString(allocator: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

fn applyUsage(usage: *llm.TokenUsage, value: std.json.Value) void {
    const object = switch (value) {
        .object => |object| object,
        else => return,
    };
    if (object.get("input_tokens")) |input| {
        switch (input) {
            .integer => |n| if (n >= 0) {
                usage.prompt_tokens = @intCast(n);
            },
            else => {},
        }
    }
    if (object.get("output_tokens")) |output| {
        switch (output) {
            .integer => |n| if (n >= 0) {
                usage.completion_tokens = @intCast(n);
            },
            else => {},
        }
    }
}

const ResponseParts = struct {
    content: ?[]const u8 = null,
    tool_calls: ?[]llm.ToolCall = null,
    usage: llm.TokenUsage = .{},
};

fn parseResponse(allocator: std.mem.Allocator, body: []const u8) AnthropicError!llm.CompletionResponse {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const parts = try parseResponseInto(arena.allocator(), body);
    return .{
        .content = parts.content,
        .tool_calls = parts.tool_calls,
        .usage = parts.usage,
        .arena = arena,
    };
}

fn parseResponseInto(arena_alloc: std.mem.Allocator, body: []const u8) AnthropicError!ResponseParts {
    var parsed = try parseJsonBody(arena_alloc, body);
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidResponse,
    };
    const content_array = switch (root.get("content") orelse return error.InvalidResponse) {
        .array => |array| array,
        else => return error.InvalidResponse,
    };

    var text_buffer: std.ArrayListUnmanaged(u8) = .empty;
    var tool_calls: std.ArrayListUnmanaged(llm.ToolCall) = .empty;

    for (content_array.items) |raw_block| {
        const block = switch (raw_block) {
            .object => |object| object,
            else => return error.InvalidResponse,
        };
        const block_type = switch (block.get("type") orelse continue) {
            .string => |text| text,
            else => continue,
        };
        if (std.mem.eql(u8, block_type, "text")) {
            if (block.get("text")) |text_value| switch (text_value) {
                .string => |text| try text_buffer.appendSlice(arena_alloc, text),
                else => {},
            };
        } else if (std.mem.eql(u8, block_type, "tool_use")) {
            const id = switch (block.get("id") orelse return error.InvalidResponse) {
                .string => |text| text,
                else => return error.InvalidResponse,
            };
            const name = switch (block.get("name") orelse return error.InvalidResponse) {
                .string => |text| text,
                else => return error.InvalidResponse,
            };
            const arguments = if (block.get("input")) |input|
                try jsonValueToString(arena_alloc, input)
            else
                try arena_alloc.dupe(u8, "{}");
            try tool_calls.append(arena_alloc, .{
                .id = try arena_alloc.dupe(u8, id),
                .name = try arena_alloc.dupe(u8, name),
                .arguments = arguments,
            });
        }
    }

    var usage: llm.TokenUsage = .{};
    if (root.get("usage")) |value| applyUsage(&usage, value);

    const content: ?[]const u8 = if (text_buffer.items.len > 0)
        try arena_alloc.dupe(u8, text_buffer.items)
    else
        null;

    return .{
        .content = content,
        .tool_calls = if (tool_calls.items.len > 0) tool_calls.items else null,
        .usage = usage,
    };
}

const ToolSlot = struct {
    index: usize,
    id: std.ArrayListUnmanaged(u8) = .empty,
    name: std.ArrayListUnmanaged(u8) = .empty,
    arguments: std.ArrayListUnmanaged(u8) = .empty,
};

fn getOrCreateSlot(
    allocator: std.mem.Allocator,
    slots: *std.ArrayListUnmanaged(ToolSlot),
    index: usize,
) std.mem.Allocator.Error!*ToolSlot {
    for (slots.items) |*slot| {
        if (slot.index == index) return slot;
    }
    try slots.append(allocator, .{ .index = index });
    return &slots.items[slots.items.len - 1];
}

/// Incremental Anthropic Messages stream session.
///
/// Chunks are fed as they arrive from `HttpClient.sendStream`; `data:` lines
/// are parsed immediately so text deltas reach the callback before the next
/// chunk arrives. A non-SSE body (server ignored `stream: true`) is buffered
/// in `raw_body` and parsed as regular JSON in `finish`.
const StreamSession = struct {
    arena_alloc: std.mem.Allocator,
    callback: llm.StreamCallback,
    /// Bytes of the current line that has not been terminated by '\n' yet.
    pending: std.ArrayListUnmanaged(u8) = .empty,
    /// Body bytes buffered until the first SSE `data:` line is seen.
    raw_body: std.ArrayListUnmanaged(u8) = .empty,
    content: std.ArrayListUnmanaged(u8) = .empty,
    tool_slots: std.ArrayListUnmanaged(ToolSlot) = .empty,
    usage: llm.TokenUsage = .{},
    saw_sse: bool = false,
    finished: bool = false,
    received_any: bool = false,
    /// First protocol/alloc error hit while feeding; `completeStream`
    /// surfaces this instead of StreamAborted/TransportError.
    failure: ?AnthropicError = null,

    fn init(arena_alloc: std.mem.Allocator, callback: llm.StreamCallback) StreamSession {
        return .{ .arena_alloc = arena_alloc, .callback = callback };
    }

    fn sink(self: *StreamSession) effects.StreamSink {
        return .{ .ctx = @ptrCast(self), .on_chunk = onChunk };
    }

    fn onChunk(ctx: *anyopaque, chunk: []const u8) effects.StreamSinkError!void {
        const self: *StreamSession = @ptrCast(@alignCast(ctx));
        return self.feed(chunk);
    }

    fn feed(self: *StreamSession, chunk: []const u8) effects.StreamSinkError!void {
        self.received_any = true;
        if (!self.saw_sse) {
            self.raw_body.appendSlice(self.arena_alloc, chunk) catch {
                self.failure = error.OutOfMemory;
                return error.StreamAborted;
            };
        }
        var data = chunk;
        while (std.mem.indexOfScalar(u8, data, '\n')) |newline| {
            const segment = data[0..newline];
            if (self.pending.items.len > 0) {
                self.pending.appendSlice(self.arena_alloc, segment) catch {
                    self.failure = error.OutOfMemory;
                    return error.StreamAborted;
                };
                self.processLine(self.pending.items) catch |err| {
                    self.failure = err;
                    return error.StreamAborted;
                };
                self.pending.clearRetainingCapacity();
            } else {
                self.processLine(segment) catch |err| {
                    self.failure = err;
                    return error.StreamAborted;
                };
            }
            data = data[newline + 1 ..];
        }
        if (data.len > 0) {
            self.pending.appendSlice(self.arena_alloc, data) catch {
                self.failure = error.OutOfMemory;
                return error.StreamAborted;
            };
        }
    }

    fn processLine(self: *StreamSession, raw_line: []const u8) AnthropicError!void {
        if (self.finished) return;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        if (!self.saw_sse) {
            self.saw_sse = true;
            self.raw_body.clearRetainingCapacity();
        }
        const payload = std.mem.trim(u8, line["data:".len..], " \t");
        if (payload.len == 0) return;

        const arena_alloc = self.arena_alloc;
        var parsed = try parseJsonBody(arena_alloc, payload);
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |object| object,
            else => return error.InvalidResponse,
        };
        const event_type = switch (root.get("type") orelse return) {
            .string => |text| text,
            else => return,
        };

        if (std.mem.eql(u8, event_type, "message_start")) {
            if (root.get("message")) |message_value| switch (message_value) {
                .object => |message_object| {
                    if (message_object.get("usage")) |value| applyUsage(&self.usage, value);
                },
                else => {},
            };
        } else if (std.mem.eql(u8, event_type, "content_block_start")) {
            const index = jsonUsize(root, "index") orelse 0;
            const block = switch (root.get("content_block") orelse return) {
                .object => |object| object,
                else => return,
            };
            const block_type = switch (block.get("type") orelse return) {
                .string => |text| text,
                else => return,
            };
            if (std.mem.eql(u8, block_type, "text")) {
                if (block.get("text")) |text_value| switch (text_value) {
                    .string => |text| if (text.len > 0) {
                        try self.content.appendSlice(arena_alloc, text);
                        self.callback.on_delta(self.callback.ctx, text, false);
                    },
                    else => {},
                };
            } else if (std.mem.eql(u8, block_type, "tool_use")) {
                const slot = try getOrCreateSlot(arena_alloc, &self.tool_slots, index);
                if (block.get("id")) |id_value| switch (id_value) {
                    .string => |text| try slot.id.appendSlice(arena_alloc, text),
                    else => {},
                };
                if (block.get("name")) |name_value| switch (name_value) {
                    .string => |text| try slot.name.appendSlice(arena_alloc, text),
                    else => {},
                };
                if (block.get("input")) |input_value| {
                    const initial = try jsonValueToString(arena_alloc, input_value);
                    if (!std.mem.eql(u8, initial, "{}")) {
                        try slot.arguments.appendSlice(arena_alloc, initial);
                    }
                }
            }
        } else if (std.mem.eql(u8, event_type, "content_block_delta")) {
            const index = jsonUsize(root, "index") orelse 0;
            const delta = switch (root.get("delta") orelse return) {
                .object => |object| object,
                else => return,
            };
            const delta_type = switch (delta.get("type") orelse return) {
                .string => |text| text,
                else => return,
            };
            if (std.mem.eql(u8, delta_type, "text_delta")) {
                if (delta.get("text")) |text_value| switch (text_value) {
                    .string => |text| if (text.len > 0) {
                        try self.content.appendSlice(arena_alloc, text);
                        self.callback.on_delta(self.callback.ctx, text, false);
                    },
                    else => {},
                };
            } else if (std.mem.eql(u8, delta_type, "input_json_delta")) {
                if (delta.get("partial_json")) |partial_value| switch (partial_value) {
                    .string => |partial| {
                        const slot = try getOrCreateSlot(arena_alloc, &self.tool_slots, index);
                        try slot.arguments.appendSlice(arena_alloc, partial);
                    },
                    else => {},
                };
            }
        } else if (std.mem.eql(u8, event_type, "message_delta")) {
            if (root.get("usage")) |value| applyUsage(&self.usage, value);
        } else if (std.mem.eql(u8, event_type, "message_stop")) {
            self.finished = true;
        } else if (std.mem.eql(u8, event_type, "error")) {
            return error.ProviderFailure;
        }
    }

    fn finish(self: *StreamSession) AnthropicError!ResponseParts {
        if (self.pending.items.len > 0) {
            try self.processLine(self.pending.items);
            self.pending.clearRetainingCapacity();
        }
        if (!self.saw_sse) {
            const parts = try parseResponseInto(self.arena_alloc, self.raw_body.items);
            if (parts.content) |text| self.callback.on_delta(self.callback.ctx, text, false);
            self.callback.on_delta(self.callback.ctx, "", true);
            return parts;
        }

        var tool_calls: ?[]llm.ToolCall = null;
        if (self.tool_slots.items.len > 0) {
            std.mem.sort(ToolSlot, self.tool_slots.items, {}, struct {
                fn lessThan(_: void, a: ToolSlot, b: ToolSlot) bool {
                    return a.index < b.index;
                }
            }.lessThan);

            const owned = try self.arena_alloc.alloc(llm.ToolCall, self.tool_slots.items.len);
            for (self.tool_slots.items, 0..) |slot, index| {
                owned[index] = .{
                    .id = try self.arena_alloc.dupe(u8, slot.id.items),
                    .name = try self.arena_alloc.dupe(u8, slot.name.items),
                    .arguments = if (slot.arguments.items.len > 0)
                        try self.arena_alloc.dupe(u8, slot.arguments.items)
                    else
                        "{}",
                };
            }
            tool_calls = owned;
        }

        const final_content: ?[]const u8 = if (self.content.items.len > 0)
            try self.arena_alloc.dupe(u8, self.content.items)
        else
            null;

        self.callback.on_delta(self.callback.ctx, "", true);
        return .{
            .content = final_content,
            .tool_calls = tool_calls,
            .usage = self.usage,
        };
    }
};

fn jsonUsize(object: std.json.ObjectMap, key: []const u8) ?usize {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────

const StubClient = struct {
    status: u16 = 200,
    body: []const u8 = "{}",
    status_script: []const u16 = &.{},
    calls: usize = 0,
    last_body_storage: [2048]u8 = undefined,
    last_body_len: usize = 0,
    saw_anthropic_version: bool = false,

    const vtable = effects.HttpClient.VTable{
        .send = sendErased,
        .name = nameErased,
        .deinit = null,
    };

    fn sendErased(ptr: *anyopaque, allocator: std.mem.Allocator, request: effects.HttpRequest) anyerror!effects.HttpResponse {
        const self: *StubClient = @ptrCast(@alignCast(ptr));
        try std.testing.expectEqual(effects.HttpMethod.POST, request.method);
        for (request.headers) |header| {
            if (std.mem.eql(u8, header.name, "anthropic-version") and std.mem.eql(u8, header.value, "2023-06-01")) {
                self.saw_anthropic_version = true;
            }
        }
        if (request.body) |body| {
            const n = @min(body.len, self.last_body_storage.len);
            @memcpy(self.last_body_storage[0..n], body[0..n]);
            self.last_body_len = n;
        }
        const status = if (self.calls < self.status_script.len)
            self.status_script[self.calls]
        else
            self.status;
        self.calls += 1;
        return .{
            .status_code = status,
            .body = try allocator.dupe(u8, self.body),
        };
    }

    fn nameErased(_: *anyopaque) []const u8 {
        return "stub";
    }

    fn capturedBody(self: *const StubClient) []const u8 {
        return self.last_body_storage[0..self.last_body_len];
    }
};

fn stubClient(stub: *StubClient) effects.HttpClient {
    return .{ .ptr = @ptrCast(stub), .vtable = &StubClient.vtable };
}

const StreamCollector = struct {
    buffer: std.Io.Writer.Allocating,
    delta_calls: usize = 0,
    done_calls: usize = 0,

    fn onDelta(ctx: *anyopaque, content: []const u8, done: bool) void {
        const self: *StreamCollector = @ptrCast(@alignCast(ctx));
        if (done) {
            self.done_calls += 1;
            return;
        }
        self.delta_calls += 1;
        self.buffer.writer.writeAll(content) catch {};
    }

    fn callback(self: *StreamCollector) llm.StreamCallback {
        return .{ .ctx = @ptrCast(self), .on_delta = onDelta };
    }
};

test "anthropic provider renders a messages request" {
    var stub = StubClient{ .body = "{\"content\":[{\"type\":\"text\",\"text\":\"hi there\"}],\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}" };
    var provider = AnthropicProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/" },
    );

    const tool_calls = [_]llm.ToolCall{.{ .id = "c1", .name = "weather", .arguments = "{\"city\":\"Zagreb\"}" }};
    var response = try provider.complete(.{
        .model = "claude-test",
        .messages = &.{
            .{ .role = .system, .content = "be brief" },
            .{ .role = .user, .content = "weather?" },
            .{ .role = .assistant, .content = null, .tool_calls = &tool_calls },
            .{ .role = .tool, .content = "sunny", .tool_call_id = "c1" },
        },
        .tools = &.{.{
            .name = "weather",
            .description = "Get weather",
            .parameters_schema = "{\"type\":\"object\"}",
        }},
    });
    defer response.deinit();

    try std.testing.expectEqualStrings("hi there", response.content.?);
    try std.testing.expectEqual(@as(u32, 10), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 4), response.usage.completion_tokens);
    try std.testing.expect(stub.saw_anthropic_version);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, stub.capturedBody(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("claude-test", root.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 1024), root.get("max_tokens").?.integer);
    try std.testing.expectEqualStrings("be brief", root.get("system").?.string);

    const messages = root.get("messages").?.array;
    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    // The assistant turn carries the tool call as a tool_use content block.
    const assistant_blocks = messages.items[1].object.get("content").?.array;
    try std.testing.expectEqualStrings("tool_use", assistant_blocks.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("weather", assistant_blocks.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("Zagreb", assistant_blocks.items[0].object.get("input").?.object.get("city").?.string);
    // The tool result is a user turn with a tool_result block.
    const tool_blocks = messages.items[2].object.get("content").?.array;
    try std.testing.expectEqualStrings("tool_result", tool_blocks.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("c1", tool_blocks.items[0].object.get("tool_use_id").?.string);

    const tools = root.get("tools").?.array;
    try std.testing.expectEqualStrings("input_schema", "input_schema");
    try std.testing.expect(tools.items[0].object.get("input_schema").?.object.get("type").?.string.len > 0);
}

test "anthropic provider parses text and tool_use blocks" {
    var stub = StubClient{
        .body = "{\"content\":[{\"type\":\"text\",\"text\":\"Let me check\"},{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"weather\",\"input\":{\"city\":\"Zagreb\"}}],\"usage\":{\"input_tokens\":20,\"output_tokens\":8}}",
    };
    var provider = AnthropicProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test" },
    );

    var response = try provider.complete(.{ .model = "m", .messages = &.{.{ .role = .user, .content = "hi" }} });
    defer response.deinit();

    try std.testing.expectEqualStrings("Let me check", response.content.?);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.?.len);
    try std.testing.expectEqualStrings("toolu_1", response.tool_calls.?[0].id);
    try std.testing.expectEqualStrings("weather", response.tool_calls.?[0].name);
    try std.testing.expectEqualStrings("{\"city\":\"Zagreb\"}", response.tool_calls.?[0].arguments);
    try std.testing.expectEqual(@as(u32, 20), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 8), response.usage.completion_tokens);
}

test "anthropic provider streams text and tool input deltas" {
    const sse =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":15,\"output_tokens\":1}}}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Checking \"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"weather\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_9\",\"name\":\"weather\",\"input\":{}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"city\\\":\\\"Za\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"greb\\\"}\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":29}}\n\n" ++
        "event: message_stop\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var stub = StubClient{ .body = sse };
    var provider = AnthropicProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test" },
    );

    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{.{ .role = .user, .content = "hi" }} }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqualStrings("Checking weather", response.content.?);
    try std.testing.expectEqualStrings("Checking weather", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.?.len);
    try std.testing.expectEqualStrings("toolu_9", response.tool_calls.?[0].id);
    try std.testing.expectEqualStrings("weather", response.tool_calls.?[0].name);
    try std.testing.expectEqualStrings("{\"city\":\"Zagreb\"}", response.tool_calls.?[0].arguments);
    try std.testing.expectEqual(@as(u32, 15), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 29), response.usage.completion_tokens);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
    try std.testing.expect(std.mem.find(u8, stub.capturedBody(), "\"stream\":true") != null);
}

test "anthropic provider falls back to a regular JSON response when server ignores stream" {
    var stub = StubClient{ .body = "{\"content\":[{\"type\":\"text\",\"text\":\"plain\"}],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}" };
    var provider = AnthropicProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test" },
    );

    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{.{ .role = .user, .content = "hi" }} }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqualStrings("plain", response.content.?);
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
}

test "anthropic provider retries transient failures and rejects bad responses" {
    var stub = StubClient{
        .body = "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"usage\":{}}",
        .status_script = &.{ 429, 200 },
    };
    var provider = AnthropicProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test", .retries = 1, .retry_base_delay_ms = 0 },
    );
    var response = try provider.complete(.{ .model = "m", .messages = &.{} });
    defer response.deinit();
    try std.testing.expectEqualStrings("ok", response.content.?);
    try std.testing.expectEqual(@as(usize, 2), stub.calls);

    var bad_stub = StubClient{ .body = "{\"content\":\"nope\"}" };
    var bad_provider = AnthropicProvider.init(
        std.testing.allocator,
        stubClient(&bad_stub),
        .{ .base_url = "https://example.test", .retries = 0 },
    );
    try std.testing.expectError(error.InvalidResponse, bad_provider.complete(.{ .model = "m", .messages = &.{} }));

    var error_stub = StubClient{ .status = 400 };
    var error_provider = AnthropicProvider.init(
        std.testing.allocator,
        stubClient(&error_stub),
        .{ .base_url = "https://example.test", .retries = 0 },
    );
    try std.testing.expectError(error.HttpError, error_provider.complete(.{ .model = "m", .messages = &.{} }));
    try std.testing.expectEqualStrings("anthropic", error_provider.provider().getName());
    error_provider.deinit();
    try std.testing.expectError(error.ProviderDeinitialized, error_provider.complete(.{ .model = "m", .messages = &.{} }));
}

const ChunkedStubClient = struct {
    status: u16 = 200,
    chunks: []const []const u8,
    fail_after_chunks: ?usize = null,
    fail_first_call: bool = false,
    calls: usize = 0,
    deltas_after_first_chunk: usize = 0,
    saw_stream: bool = false,
    collector: ?*StreamCollector = null,

    const vtable = effects.HttpClient.VTable{
        .send = sendErased,
        .send_stream = sendStreamErased,
        .name = nameErased,
        .deinit = null,
    };

    fn sendErased(_: *anyopaque, _: std.mem.Allocator, _: effects.HttpRequest) anyerror!effects.HttpResponse {
        return error.Unsupported;
    }

    fn sendStreamErased(ptr: *anyopaque, allocator: std.mem.Allocator, request: effects.HttpRequest, sink: effects.StreamSink) effects.HttpStreamError!effects.HttpStreamStatus {
        _ = allocator;
        const self: *ChunkedStubClient = @ptrCast(@alignCast(ptr));
        if (request.body) |body| {
            self.saw_stream = std.mem.find(u8, body, "\"stream\":true") != null;
        }
        self.calls += 1;
        if (self.fail_first_call and self.calls == 1) return error.TransportError;
        for (self.chunks, 0..) |chunk, index| {
            if (self.fail_after_chunks) |limit| {
                if (index == limit) return error.TransportError;
            }
            try sink.on_chunk(sink.ctx, chunk);
            if (index == 0) {
                if (self.collector) |collector| self.deltas_after_first_chunk = collector.delta_calls;
            }
        }
        return .{ .status_code = self.status };
    }

    fn nameErased(_: *anyopaque) []const u8 {
        return "anthropic-chunked-stub";
    }
};

fn chunkedClient(stub: *ChunkedStubClient) effects.HttpClient {
    return .{ .ptr = @ptrCast(stub), .vtable = &ChunkedStubClient.vtable };
}

test "anthropic provider streams deltas incrementally as chunks arrive" {
    const chunk_one =
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":6,\"output_tokens\":1}}}\n\n" ++
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hel\"}}\n\n";
    const chunk_two_head = "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"lo ";
    const chunk_two_tail = "world\"}}\n\n" ++
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
    const chunks = [_][]const u8{ chunk_one, chunk_two_head, chunk_two_tail };

    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..], .collector = &collector };
    var provider = AnthropicProvider.init(std.testing.allocator, chunkedClient(&stub), .{ .base_url = "https://example.test" });

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{.{ .role = .user, .content = "hi" }} }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqual(@as(usize, 1), stub.deltas_after_first_chunk);
    try std.testing.expectEqualStrings("Hello world", response.content.?);
    try std.testing.expectEqualStrings("Hello world", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 2), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
    try std.testing.expect(stub.saw_stream);
    try std.testing.expectEqual(@as(u32, 6), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 5), response.usage.completion_tokens);
}

test "anthropic provider aborts the stream on an error event" {
    const chunks = [_][]const u8{
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"oops\"}}\n\n",
        "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}\n\n",
    };
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..] };
    var provider = AnthropicProvider.init(std.testing.allocator, chunkedClient(&stub), .{ .base_url = "https://example.test" });

    try std.testing.expectError(error.ProviderFailure, provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback()));
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 0), collector.done_calls);
    try std.testing.expectEqualStrings("oops", collector.buffer.written());
}

test "anthropic provider retries streaming failures only before data arrives" {
    const chunks = [_][]const u8{
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
            "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    };
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();

    // First attempt fails before pushing any chunk: the provider retries.
    var retry_stub = ChunkedStubClient{ .chunks = chunks[0..1], .fail_first_call = true, .collector = &collector };
    var retry_provider = AnthropicProvider.init(
        std.testing.allocator,
        chunkedClient(&retry_stub),
        .{ .base_url = "https://example.test", .retries = 1, .retry_base_delay_ms = 0 },
    );
    var response = try retry_provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback());
    defer response.deinit();
    try std.testing.expectEqual(@as(usize, 2), retry_stub.calls);
    try std.testing.expectEqualStrings("ok", response.content.?);
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);

    // A failure after a delta was delivered is not retried.
    var partial_collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer partial_collector.buffer.deinit();
    var partial_stub = ChunkedStubClient{ .chunks = chunks[0..], .fail_after_chunks = 1, .collector = &partial_collector };
    var partial_provider = AnthropicProvider.init(
        std.testing.allocator,
        chunkedClient(&partial_stub),
        .{ .base_url = "https://example.test", .retries = 2, .retry_base_delay_ms = 0 },
    );
    try std.testing.expectError(error.TransportError, partial_provider.completeStream(.{ .model = "m", .messages = &.{} }, partial_collector.callback()));
    try std.testing.expectEqual(@as(usize, 1), partial_stub.calls);
    try std.testing.expectEqual(@as(usize, 1), partial_collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 0), partial_collector.done_calls);
}

test "anthropic provider buffers a split non-SSE response and falls back to JSON" {
    const chunks = [_][]const u8{
        "{\"content\":[{\"type\":\"text\",",
        "\"text\":\"plain\"}],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}",
    };
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..] };
    var provider = AnthropicProvider.init(std.testing.allocator, chunkedClient(&stub), .{ .base_url = "https://example.test" });

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqualStrings("plain", response.content.?);
    try std.testing.expectEqualStrings("plain", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
}
