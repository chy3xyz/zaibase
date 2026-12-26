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
//! - request: {model, messages, tools, temperature, max_tokens, stream?}
//! - response: choices[0].message.content / choices[0].message.tool_calls
//!   plus an optional usage object.
//! - streaming (`completeStream`): server-sent events, one JSON object per
//!   `data:` line (`choices[0].delta.content` / `delta.tool_calls`), ended by
//!   `data: [DONE]`. Servers that ignore `stream` and answer with a regular
//!   JSON document are handled transparently.
//! - retries: HTTP 429, 5xx and transport failures are retried with
//!   exponential backoff when `RetryConfig` allows it.

const std = @import("std");
const llm = @import("../llm_provider.zig");
const effects = @import("../../effects/root.zig");

/// Errors returned by the HTTP provider.
pub const HttpProviderError = error{
    /// The provider was used after deinitialisation.
    ProviderDeinitialized,
    /// The server returned a non-2xx status.
    HttpError,
    /// The response body was not valid JSON / SSE.
    InvalidResponse,
    /// The JSON response lacked choices[0].message.
    MissingChoice,
    /// Transport or response handling failed.
    TransportError,
} || std.mem.Allocator.Error;

/// Retry/backoff behaviour for transient HTTP failures (HTTP 429, 5xx and
/// transport errors).
pub const RetryConfig = struct {
    /// Additional attempts after the first request (0 disables retries).
    retries: u8 = 2,
    /// Delay before the first retry; it doubles on every further retry.
    base_delay_ms: u64 = 200,
    /// Upper bound of a single backoff delay.
    max_delay_ms: u64 = 5_000,
    /// Clock used to sleep between attempts. When null the provider retries
    /// immediately without sleeping (tests, deterministic runs).
    clock: ?effects.Clock = null,
};

/// Configuration for the HTTP provider.
pub const HttpProviderConfig = struct {
    /// Server root, without a trailing slash; the provider appends
    /// "/chat/completions".
    base_url: []const u8,
    /// Extra headers, e.g. an Authorization header carrying the API key.
    headers: []const effects.HttpHeader = &.{},
    /// Name reported through the provider interface.
    name: []const u8 = "http",
    /// Retry policy for transient failures.
    retry: RetryConfig = .{},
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
        return .{ .allocator = allocator, .http = http, .config = config, .name = config.name };
    }

    /// Expose the provider through the erased interface.
    pub fn provider(self: *Self) llm.LlmProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn complete(self: *Self, request: llm.CompletionRequest) HttpProviderError!llm.CompletionResponse {
        if (self.deinitialized) return error.ProviderDeinitialized;

        const url = try buildUrl(self.allocator, self.config.base_url);
        defer self.allocator.free(url);

        const payload = try renderRequest(self.allocator, request);
        defer self.allocator.free(payload);

        var response = try self.sendWithRetries(.{
            .method = .POST,
            .url = url,
            .headers = self.config.headers,
            .body = payload,
        });
        defer response.deinit(self.allocator);

        return parseResponse(self.allocator, response.body);
    }

    /// Complete a request as a server-sent event stream.
    ///
    /// When the injected `HttpClient` supports streaming (`send_stream`),
    /// body chunks are parsed as they arrive and `callback.on_delta` fires
    /// before the response finishes. Buffered clients still work: their body
    /// is delivered as one chunk. Tool call deltas are accumulated into
    /// complete tool calls on the returned response, and `done` is reported
    /// once at the end.
    pub fn completeStream(self: *Self, request: llm.CompletionRequest, callback: llm.StreamCallback) HttpProviderError!llm.CompletionResponse {
        if (self.deinitialized) return error.ProviderDeinitialized;

        var stream_request = request;
        stream_request.stream = true;

        const url = try buildUrl(self.allocator, self.config.base_url);
        defer self.allocator.free(url);

        const payload = try renderRequest(self.allocator, stream_request);
        defer self.allocator.free(payload);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const max_retries: u32 = self.config.retry.retries;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            _ = arena.reset(.retain_capacity);

            var session = SseSession.init(arena.allocator(), callback);
            const status = self.http.sendStream(self.allocator, .{
                .method = .POST,
                .url = url,
                .headers = self.config.headers,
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

    /// Send a request, retrying transient failures with exponential backoff.
    fn sendWithRetries(self: *Self, request: effects.HttpRequest) HttpProviderError!effects.HttpResponse {
        const max_retries: u32 = self.config.retry.retries;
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

    fn waitBeforeRetry(self: *Self, attempt: u32) void {
        const delay = retryDelayMs(self.config.retry, attempt);
        if (delay == 0) return;
        if (self.config.retry.clock) |clock| clock.sleepMs(delay);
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

/// Delay for the given retry attempt: `base_delay_ms * 2^attempt`, capped at
/// `max_delay_ms`.
fn retryDelayMs(retry: RetryConfig, attempt: u32) u64 {
    if (retry.base_delay_ms == 0) return 0;
    const max = if (retry.max_delay_ms == 0) retry.base_delay_ms else retry.max_delay_ms;
    var delay = retry.base_delay_ms;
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

fn buildUrl(allocator: std.mem.Allocator, base_url: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/chat/completions", .{trimmed});
}

/// Append a JSON string literal. Escaping is delegated to `std.json` so
/// control characters and quotes are always encoded correctly (RULES §6).
fn appendJsonString(buffer: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!void {
    try buffer.print(allocator, "{f}", .{std.json.fmt(text, .{})});
}

fn renderRole(buffer: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, role: llm.Message.Role) std.mem.Allocator.Error!void {
    const text = switch (role) {
        .system => "system",
        .user => "user",
        .assistant => "assistant",
        .tool => "tool",
    };
    try buffer.append(allocator, '"');
    try buffer.appendSlice(allocator, text);
    try buffer.append(allocator, '"');
}

fn renderRequest(allocator: std.mem.Allocator, request: llm.CompletionRequest) std.mem.Allocator.Error![]u8 {
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(allocator);

    try buffer.appendSlice(allocator, "{\"model\":");
    try appendJsonString(&buffer, allocator, request.model);

    try buffer.appendSlice(allocator, ",\"messages\":[");
    for (request.messages, 0..) |message, index| {
        if (index > 0) try buffer.append(allocator, ',');
        try buffer.append(allocator, '{');
        try buffer.appendSlice(allocator, "\"role\":");
        try renderRole(&buffer, allocator, message.role);
        if (message.content) |content| {
            try buffer.appendSlice(allocator, ",\"content\":");
            try appendJsonString(&buffer, allocator, content);
        }
        if (message.tool_call_id) |tool_call_id| {
            try buffer.appendSlice(allocator, ",\"tool_call_id\":");
            try appendJsonString(&buffer, allocator, tool_call_id);
        }
        if (message.tool_calls) |tool_calls| {
            try buffer.appendSlice(allocator, ",\"tool_calls\":[");
            for (tool_calls, 0..) |call, call_index| {
                if (call_index > 0) try buffer.append(allocator, ',');
                try buffer.append(allocator, '{');
                try buffer.appendSlice(allocator, "\"id\":");
                try appendJsonString(&buffer, allocator, call.id);
                try buffer.appendSlice(allocator, ",\"type\":\"function\",\"function\":{");
                try buffer.appendSlice(allocator, "\"name\":");
                try appendJsonString(&buffer, allocator, call.name);
                try buffer.appendSlice(allocator, ",\"arguments\":");
                try appendJsonString(&buffer, allocator, call.arguments);
                try buffer.appendSlice(allocator, "}}");
            }
            try buffer.append(allocator, ']');
        }
        try buffer.append(allocator, '}');
    }
    try buffer.append(allocator, ']');

    if (request.tools) |tools| {
        try buffer.appendSlice(allocator, ",\"tools\":[");
        for (tools, 0..) |tool, index| {
            if (index > 0) try buffer.append(allocator, ',');
            try buffer.append(allocator, '{');
            try buffer.appendSlice(allocator, "\"type\":\"function\",\"function\":{");
            try buffer.appendSlice(allocator, "\"name\":");
            try appendJsonString(&buffer, allocator, tool.name);
            try buffer.appendSlice(allocator, ",\"description\":");
            try appendJsonString(&buffer, allocator, tool.description);
            try buffer.appendSlice(allocator, ",\"parameters\":");
            try buffer.appendSlice(allocator, tool.parameters_schema);
            try buffer.appendSlice(allocator, "}}");
        }
        try buffer.append(allocator, ']');
    }

    try buffer.appendSlice(allocator, ",\"temperature\":");
    try buffer.print(allocator, "{d}", .{request.temperature});
    if (request.max_tokens) |max_tokens| {
        try buffer.appendSlice(allocator, ",\"max_tokens\":");
        try buffer.print(allocator, "{d}", .{max_tokens});
    }
    if (request.stream) {
        try buffer.appendSlice(allocator, ",\"stream\":true");
    }
    try buffer.append(allocator, '}');

    return buffer.toOwnedSlice(allocator);
}

fn parseJsonBody(allocator: std.mem.Allocator, body: []const u8) HttpProviderError!std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
}

const ResponseParts = struct {
    content: ?[]const u8 = null,
    tool_calls: ?[]llm.ToolCall = null,
    usage: llm.TokenUsage = .{},
};

fn parseResponse(allocator: std.mem.Allocator, body: []const u8) HttpProviderError!llm.CompletionResponse {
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

fn parseResponseInto(arena_allocator: std.mem.Allocator, body: []const u8) HttpProviderError!ResponseParts {
    var parsed = try parseJsonBody(arena_allocator, body);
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
    if (root.get("usage")) |value| applyUsage(&usage, value);

    return .{
        .content = content,
        .tool_calls = tool_calls,
        .usage = usage,
    };
}

fn applyUsage(usage: *llm.TokenUsage, value: std.json.Value) void {
    const object = switch (value) {
        .object => |object| object,
        else => return,
    };
    if (object.get("prompt_tokens")) |prompt| {
        switch (prompt) {
            .integer => |n| if (n >= 0) {
                usage.prompt_tokens = @intCast(n);
            },
            else => {},
        }
    }
    if (object.get("completion_tokens")) |completion| {
        switch (completion) {
            .integer => |n| if (n >= 0) {
                usage.completion_tokens = @intCast(n);
            },
            else => {},
        }
    }
}

const ToolCallSlot = struct {
    index: usize,
    id: std.ArrayListUnmanaged(u8) = .empty,
    name: std.ArrayListUnmanaged(u8) = .empty,
    arguments: std.ArrayListUnmanaged(u8) = .empty,
};

fn getOrCreateToolSlot(
    allocator: std.mem.Allocator,
    slots: *std.ArrayListUnmanaged(ToolCallSlot),
    index: usize,
) std.mem.Allocator.Error!*ToolCallSlot {
    for (slots.items) |*slot| {
        if (slot.index == index) return slot;
    }
    try slots.append(allocator, .{ .index = index });
    return &slots.items[slots.items.len - 1];
}

fn jsonUsize(object: std.json.ObjectMap, key: []const u8) ?usize {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

/// Incremental OpenAI-compatible server-sent-event session.
///
/// Chunks are fed as they arrive from `HttpClient.sendStream`; complete lines
/// are parsed immediately so content deltas reach the callback before the next
/// chunk arrives. A response that is not SSE (server ignored `stream: true`)
/// is buffered in `raw_body` and parsed as regular JSON in `finish`.
const SseSession = struct {
    arena_alloc: std.mem.Allocator,
    callback: llm.StreamCallback,
    /// Bytes of the current line that has not been terminated by '\n' yet.
    pending: std.ArrayListUnmanaged(u8) = .empty,
    /// Body bytes buffered until the first SSE `data:` line is seen.
    raw_body: std.ArrayListUnmanaged(u8) = .empty,
    content: std.ArrayListUnmanaged(u8) = .empty,
    tool_slots: std.ArrayListUnmanaged(ToolCallSlot) = .empty,
    usage: llm.TokenUsage = .{},
    saw_sse: bool = false,
    finished: bool = false,
    received_any: bool = false,
    /// First parse/alloc error hit while feeding; `completeStream` surfaces
    /// this instead of the generic StreamAborted/TransportError.
    failure: ?HttpProviderError = null,

    fn init(arena_alloc: std.mem.Allocator, callback: llm.StreamCallback) SseSession {
        return .{ .arena_alloc = arena_alloc, .callback = callback };
    }

    fn sink(self: *SseSession) effects.StreamSink {
        return .{ .ctx = @ptrCast(self), .on_chunk = onChunk };
    }

    fn onChunk(ctx: *anyopaque, chunk: []const u8) effects.StreamSinkError!void {
        const self: *SseSession = @ptrCast(@alignCast(ctx));
        return self.feed(chunk);
    }

    fn feed(self: *SseSession, chunk: []const u8) effects.StreamSinkError!void {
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

    fn processLine(self: *SseSession, raw_line: []const u8) HttpProviderError!void {
        if (self.finished) return;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, "data:")) return;
        if (!self.saw_sse) {
            self.saw_sse = true;
            self.raw_body.clearRetainingCapacity();
        }
        const payload = std.mem.trim(u8, line["data:".len..], " \t");
        if (payload.len == 0) return;
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.finished = true;
            return;
        }

        const arena_alloc = self.arena_alloc;
        var parsed = try parseJsonBody(arena_alloc, payload);
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |object| object,
            else => return error.InvalidResponse,
        };
        if (root.get("usage")) |value| applyUsage(&self.usage, value);

        const choices_value = root.get("choices") orelse return;
        const choices = switch (choices_value) {
            .array => |array| array,
            else => return error.InvalidResponse,
        };
        if (choices.items.len == 0) return;

        const choice = switch (choices.items[0]) {
            .object => |object| object,
            else => return error.InvalidResponse,
        };
        const delta_value = choice.get("delta") orelse choice.get("message") orelse return;
        const delta = switch (delta_value) {
            .object => |object| object,
            else => return error.InvalidResponse,
        };

        if (delta.get("content")) |value| switch (value) {
            .string => |text| if (text.len > 0) {
                try self.content.appendSlice(arena_alloc, text);
                self.callback.on_delta(self.callback.ctx, text, false);
            },
            .null => {},
            else => return error.InvalidResponse,
        };

        if (delta.get("tool_calls")) |value| switch (value) {
            .array => |calls| {
                for (calls.items) |raw_call| {
                    const call = switch (raw_call) {
                        .object => |object| object,
                        else => return error.InvalidResponse,
                    };
                    const index = jsonUsize(call, "index") orelse 0;
                    const slot = try getOrCreateToolSlot(arena_alloc, &self.tool_slots, index);
                    if (call.get("id")) |id_value| switch (id_value) {
                        .string => |text| try slot.id.appendSlice(arena_alloc, text),
                        else => {},
                    };
                    if (call.get("function")) |function_value| switch (function_value) {
                        .object => |function_object| {
                            if (function_object.get("name")) |name_value| switch (name_value) {
                                .string => |text| try slot.name.appendSlice(arena_alloc, text),
                                else => {},
                            };
                            if (function_object.get("arguments")) |arguments_value| switch (arguments_value) {
                                .string => |text| try slot.arguments.appendSlice(arena_alloc, text),
                                else => {},
                            };
                        },
                        else => {},
                    };
                }
            },
            .null => {},
            else => return error.InvalidResponse,
        };
    }

    fn finish(self: *SseSession) HttpProviderError!ResponseParts {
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
            std.mem.sort(ToolCallSlot, self.tool_slots.items, {}, struct {
                fn lessThan(_: void, a: ToolCallSlot, b: ToolCallSlot) bool {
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

// ── Tests ────────────────────────────────────────────────────────────────────

const StubResponse = struct {
    status: u16 = 200,
    body: []const u8 = "{}",
};

const StubClient = struct {
    status: u16 = 200,
    body: []const u8 = "{}",
    /// Optional scripted statuses, consumed one per call (falls back to status).
    status_script: []const u16 = &.{},
    calls: usize = 0,
    last_body_storage: [1024]u8 = undefined,
    last_body_len: usize = 0,

    const vtable = effects.HttpClient.VTable{
        .send = sendErased,
        .name = nameErased,
        .deinit = null,
    };

    fn sendErased(ptr: *anyopaque, allocator: std.mem.Allocator, request: effects.HttpRequest) anyerror!effects.HttpResponse {
        const self: *StubClient = @ptrCast(@alignCast(ptr));
        try std.testing.expectEqual(effects.HttpMethod.POST, request.method);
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

const FakeClock = struct {
    sleeps: [8]u64 = undefined,
    count: usize = 0,

    const vtable = effects.Clock.VTable{
        .now_unix_ms = nowErased,
        .monotonic_ns = monotonicErased,
        .sleep_ms = sleepErased,
        .name = nameErased,
        .deinit = null,
    };

    fn clock(self: *FakeClock) effects.Clock {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    fn nowErased(_: *anyopaque) i64 {
        return 0;
    }

    fn monotonicErased(_: *anyopaque) u64 {
        return 0;
    }

    fn sleepErased(ptr: *anyopaque, ms: u64) void {
        const self: *FakeClock = @ptrCast(@alignCast(ptr));
        if (self.count < self.sleeps.len) {
            self.sleeps[self.count] = ms;
            self.count += 1;
        }
    }

    fn nameErased(_: *anyopaque) []const u8 {
        return "fake";
    }
};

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

test "http provider escapes request strings through std.json" {
    var stub = StubClient{ .body = "{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}" };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    const tricky = "he said \"hi\"\nline\ttab";
    var response = try provider.complete(.{
        .model = "m",
        .messages = &.{.{ .role = .user, .content = tricky }},
    });
    defer response.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, stub.capturedBody(), .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array;
    try std.testing.expectEqualStrings(tricky, messages.items[0].object.get("content").?.string);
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
    var stub = StubClient{ .status = 500, .status_script = &.{ 500, 500, 500 } };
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

test "http provider streams content deltas over SSE" {
    const sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}\n\n" ++
        "data: [DONE]\n\n";
    var stub = StubClient{ .body = sse };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();

    var response = try provider.completeStream(.{
        .model = "m",
        .messages = &.{.{ .role = .user, .content = "hi" }},
    }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqualStrings("Hello", response.content.?);
    try std.testing.expectEqualStrings("Hello", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 2), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
    try std.testing.expectEqual(@as(u32, 5), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 2), response.usage.completion_tokens);
    try std.testing.expect(std.mem.find(u8, stub.capturedBody(), "\"stream\":true") != null);
}

test "http provider assembles streamed tool call deltas" {
    const sse =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"weather\",\"arguments\":\"{\\\"ci\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"ty\\\":\\\"Zagreb\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    var stub = StubClient{ .body = sse };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback());
    defer response.deinit();

    try std.testing.expect(response.content == null);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.?.len);
    try std.testing.expectEqualStrings("call_1", response.tool_calls.?[0].id);
    try std.testing.expectEqualStrings("weather", response.tool_calls.?[0].name);
    try std.testing.expectEqualStrings("{\"city\":\"Zagreb\"}", response.tool_calls.?[0].arguments);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
}

test "http provider falls back to a regular JSON response when server ignores stream" {
    var stub = StubClient{ .body = "{\"choices\":[{\"message\":{\"content\":\"plain\"}}]}" };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqualStrings("plain", response.content.?);
    try std.testing.expectEqualStrings("plain", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
}

test "http provider retries transient failures with exponential backoff" {
    var stub = StubClient{
        .body = "{\"choices\":[{\"message\":{\"content\":\"recovered\"}}]}",
        .status_script = &.{ 429, 503, 200 },
    };
    var fake_clock = FakeClock{};
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{
            .base_url = "https://example.test/v1",
            .retry = .{
                .retries = 2,
                .base_delay_ms = 10,
                .max_delay_ms = 40,
                .clock = fake_clock.clock(),
            },
        },
    );

    var response = try provider.complete(.{ .model = "m", .messages = &.{} });
    defer response.deinit();

    try std.testing.expectEqualStrings("recovered", response.content.?);
    try std.testing.expectEqual(@as(usize, 3), stub.calls);
    try std.testing.expectEqual(@as(usize, 2), fake_clock.count);
    try std.testing.expectEqual(@as(u64, 10), fake_clock.sleeps[0]);
    try std.testing.expectEqual(@as(u64, 20), fake_clock.sleeps[1]);
}

test "http provider does not retry non-transient client errors" {
    var stub = StubClient{ .status = 400, .status_script = &.{ 400, 200 } };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );
    try std.testing.expectError(error.HttpError, provider.complete(.{ .model = "m", .messages = &.{} }));
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
}

test "http provider stops retrying after the budget is exhausted" {
    var stub = StubClient{ .status = 500, .status_script = &.{ 500, 500, 500 } };
    var provider = HttpProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1", .retry = .{ .retries = 1, .base_delay_ms = 0 } },
    );
    try std.testing.expectError(error.HttpError, provider.complete(.{ .model = "m", .messages = &.{} }));
    try std.testing.expectEqual(@as(usize, 2), stub.calls);
}

const ChunkedStubClient = struct {
    status: u16 = 200,
    chunks: []const []const u8,
    /// When set, every attempt fails once chunk `limit` is about to be pushed.
    fail_after_chunks: ?usize = null,
    /// When true, the first call fails before any chunk is pushed.
    fail_first_call: bool = false,
    calls: usize = 0,
    /// Collector delta count captured right after the first chunk was
    /// delivered, before later chunks were pushed.
    deltas_after_first_chunk: usize = 0,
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
        _ = request;
        const self: *ChunkedStubClient = @ptrCast(@alignCast(ptr));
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
        return "chunked-stub";
    }
};

fn chunkedClient(stub: *ChunkedStubClient) effects.HttpClient {
    return .{ .ptr = @ptrCast(stub), .vtable = &ChunkedStubClient.vtable };
}

test "http provider streams deltas incrementally as chunks arrive" {
    const event_one = "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n";
    const event_two_head = "data: {\"choices\":[{\"delta\":{\"content\":\" wo";
    const event_two_tail = "rld\"}}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}\n\ndata: [DONE]\n\n";
    const chunks = [_][]const u8{ event_one, event_two_head, event_two_tail };

    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..], .collector = &collector };
    var provider = HttpProvider.init(
        std.testing.allocator,
        chunkedClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    var response = try provider.completeStream(.{
        .model = "m",
        .messages = &.{.{ .role = .user, .content = "hi" }},
    }, collector.callback());
    defer response.deinit();

    // The first delta was delivered while only the first chunk had arrived,
    // before the second (mid-line) and third chunks were pushed.
    try std.testing.expectEqual(@as(usize, 1), stub.deltas_after_first_chunk);
    try std.testing.expectEqualStrings("Hello world", response.content.?);
    try std.testing.expectEqualStrings("Hello world", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 2), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    try std.testing.expectEqual(@as(u32, 3), response.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 2), response.usage.completion_tokens);
}

test "http provider assembles tool calls split across stream chunks" {
    const chunks = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_7\",\"function\":{\"name\":\"weather\",\"arguments\":\"{\\\"ci",
        "ty\\\":\\\"Zagreb\\\"}\"}}]}}]}\n\ndata: [DONE]\n\n",
    };
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..], .collector = &collector };
    var provider = HttpProvider.init(
        std.testing.allocator,
        chunkedClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback());
    defer response.deinit();

    try std.testing.expect(response.content == null);
    try std.testing.expectEqual(@as(usize, 1), response.tool_calls.?.len);
    try std.testing.expectEqualStrings("call_7", response.tool_calls.?[0].id);
    try std.testing.expectEqualStrings("weather", response.tool_calls.?[0].name);
    try std.testing.expectEqualStrings("{\"city\":\"Zagreb\"}", response.tool_calls.?[0].arguments);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
}

test "http provider retries streaming transport failures before any chunk arrives" {
    const chunks = [_][]const u8{"data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n"};
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..], .fail_first_call = true, .collector = &collector };
    var provider = HttpProvider.init(
        std.testing.allocator,
        chunkedClient(&stub),
        .{ .base_url = "https://example.test/v1", .retry = .{ .retries = 1, .base_delay_ms = 0 } },
    );

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqual(@as(usize, 2), stub.calls);
    try std.testing.expectEqualStrings("ok", response.content.?);
    try std.testing.expectEqualStrings("ok", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
}

test "http provider does not retry streaming failures after a delta was delivered" {
    const chunks = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n",
        "data: [DONE]\n\n",
    };
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..], .fail_after_chunks = 1, .collector = &collector };
    var provider = HttpProvider.init(
        std.testing.allocator,
        chunkedClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    try std.testing.expectError(error.TransportError, provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback()));
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 0), collector.done_calls);
    try std.testing.expectEqualStrings("partial", collector.buffer.written());
}

test "http provider aborts the stream on malformed SSE payloads" {
    const chunks = [_][]const u8{"data: not-json\n\ndata: [DONE]\n\n"};
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..] };
    var provider = HttpProvider.init(
        std.testing.allocator,
        chunkedClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    try std.testing.expectError(error.InvalidResponse, provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback()));
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    try std.testing.expectEqual(@as(usize, 0), collector.done_calls);
}

test "http provider buffers a split non-SSE response and falls back to JSON" {
    const chunks = [_][]const u8{
        "{\"choices\":[{\"message\":",
        "{\"content\":\"plain\"}}]}",
    };
    var collector = StreamCollector{ .buffer = std.Io.Writer.Allocating.init(std.testing.allocator) };
    defer collector.buffer.deinit();
    var stub = ChunkedStubClient{ .chunks = chunks[0..] };
    var provider = HttpProvider.init(
        std.testing.allocator,
        chunkedClient(&stub),
        .{ .base_url = "https://example.test/v1" },
    );

    var response = try provider.completeStream(.{ .model = "m", .messages = &.{} }, collector.callback());
    defer response.deinit();

    try std.testing.expectEqualStrings("plain", response.content.?);
    try std.testing.expectEqualStrings("plain", collector.buffer.written());
    try std.testing.expectEqual(@as(usize, 1), collector.delta_calls);
    try std.testing.expectEqual(@as(usize, 1), collector.done_calls);
}
