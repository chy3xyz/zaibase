//! Embedding providers for retrieval-augmented generation.
//!
//! The interface mirrors the rest of the framework: a vtable that callers use
//! and concrete implementations behind it. Two implementations ship in the
//! substrate:
//! - `HashingEmbeddingProvider`: deterministic, offline, zero dependencies;
//! - `HttpEmbeddingProvider`: OpenAI-compatible `/embeddings` endpoint over an
//!   injected effects.HttpClient (API keys stay in the product layer).

const std = @import("std");
const effects = @import("../../effects/root.zig");

/// Errors an embedding provider may report.
pub const EmbeddingError = error{
    /// The provider was used after deinitialisation.
    ProviderDeinitialized,
    /// The transport failed.
    TransportError,
    /// The server returned a non-2xx status.
    HttpError,
    /// The response payload did not match the embeddings protocol.
    InvalidResponse,
    /// Generic provider failure.
    ProviderFailure,
    /// The caller supplied invalid input (e.g. zero dimensions).
    InvalidInput,
} || std.mem.Allocator.Error;

/// One embedding vector.
pub const Embedding = struct {
    vector: []f32,
};

/// Release a slice of embeddings together with their vectors.
pub fn freeEmbeddings(allocator: std.mem.Allocator, embeddings: []Embedding) void {
    for (embeddings) |item| allocator.free(item.vector);
    allocator.free(embeddings);
}

/// Embedding provider vtable interface.
pub const EmbeddingProvider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        embed: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, texts: []const []const u8) EmbeddingError![]Embedding,
        name: *const fn (ptr: *anyopaque) []const u8,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    /// Embed every text, returning one embedding per input in order.
    pub fn embed(self: EmbeddingProvider, allocator: std.mem.Allocator, texts: []const []const u8) EmbeddingError![]Embedding {
        return self.vtable.embed(self.ptr, allocator, texts);
    }

    pub fn name(self: EmbeddingProvider) []const u8 {
        return self.vtable.name(self.ptr);
    }

    pub fn deinit(self: EmbeddingProvider) void {
        self.vtable.deinit(self.ptr);
    }
};

/// Deterministic, offline embedding provider based on feature hashing.
///
/// Text is split into lowercase ASCII alphanumeric tokens; each token is
/// hashed into one dimension with a signed contribution. The resulting vector
/// is L2-normalised so cosine similarity behaves like token overlap. This is
/// intentionally simple: it makes retrieval testable and runnable without a
/// network, while production deployments inject a real embedding model.
pub const HashingEmbeddingProvider = struct {
    allocator: std.mem.Allocator,
    dimensions: usize,
    name: []const u8 = "hashing",
    calls: usize = 0,
    deinitialized: bool = false,

    const Self = @This();

    const vtable = EmbeddingProvider.VTable{
        .embed = embedErased,
        .name = nameErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator, dimensions: usize) EmbeddingError!Self {
        if (dimensions == 0) return error.InvalidInput;
        return .{ .allocator = allocator, .dimensions = dimensions };
    }

    pub fn provider(self: *Self) EmbeddingProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn embed(self: *Self, allocator: std.mem.Allocator, texts: []const []const u8) EmbeddingError![]Embedding {
        if (self.deinitialized) return error.ProviderDeinitialized;

        const result = try allocator.alloc(Embedding, texts.len);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |item| allocator.free(item.vector);
            allocator.free(result);
        }

        for (texts, 0..) |text, index| {
            const vector = try allocator.alloc(f32, self.dimensions);
            @memset(vector, 0);
            fillHashingVector(text, vector);
            result[index] = .{ .vector = vector };
            built += 1;
        }

        self.calls += 1;
        return result;
    }

    pub fn deinit(self: *Self) void {
        self.deinitialized = true;
    }

    fn embedErased(ptr: *anyopaque, allocator: std.mem.Allocator, texts: []const []const u8) EmbeddingError![]Embedding {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.embed(allocator, texts);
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

fn fillHashingVector(text: []const u8, vector: []f32) void {
    const offset: u64 = 1469598103934665603;
    const prime: u64 = 1099511628211;

    var hash: u64 = offset;
    var has_token = false;
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte)) {
            hash ^= std.ascii.toLower(byte);
            hash *%= prime;
            has_token = true;
        } else if (has_token) {
            addHashedToken(vector, hash);
            hash = offset;
            has_token = false;
        }
    }
    if (has_token) addHashedToken(vector, hash);

    var norm_sq: f32 = 0;
    for (vector) |value| norm_sq += value * value;
    if (norm_sq > 0) {
        const inv = 1.0 / @sqrt(norm_sq);
        for (vector) |*value| value.* *= inv;
    }
}

fn addHashedToken(vector: []f32, hash: u64) void {
    const index: usize = @intCast(hash % vector.len);
    const sign: f32 = if (((hash >> 63) & 1) == 0) 1.0 else -1.0;
    vector[index] += sign;
}

/// Configuration for the OpenAI-compatible HTTP embedding provider.
pub const HttpEmbeddingConfig = struct {
    /// Server root without a trailing slash; the provider appends "/embeddings".
    base_url: []const u8 = "https://api.openai.com/v1",
    /// Embedding model name.
    model: []const u8 = "text-embedding-3-small",
    /// Extra headers, e.g. `Authorization: Bearer <key>`.
    headers: []const effects.HttpHeader = &.{},
    /// Name reported through the provider interface.
    name: []const u8 = "http-embeddings",
    /// Additional attempts after the first request (0 disables retries).
    retries: u8 = 1,
    /// Delay before the first retry; doubles on every further retry.
    retry_base_delay_ms: u64 = 200,
    /// Upper bound of a single backoff delay.
    retry_max_delay_ms: u64 = 5_000,
    /// Clock used to sleep between attempts; null retries without sleeping.
    clock: ?effects.Clock = null,
};

/// OpenAI-compatible `/embeddings` provider backed by an effects.HttpClient.
pub const HttpEmbeddingProvider = struct {
    allocator: std.mem.Allocator,
    http: effects.HttpClient,
    config: HttpEmbeddingConfig,
    name: []const u8 = "http-embeddings",
    deinitialized: bool = false,

    const Self = @This();

    const vtable = EmbeddingProvider.VTable{
        .embed = embedErased,
        .name = nameErased,
        .deinit = deinitErased,
    };

    pub fn init(allocator: std.mem.Allocator, http: effects.HttpClient, config: HttpEmbeddingConfig) Self {
        return .{ .allocator = allocator, .http = http, .config = config, .name = config.name };
    }

    pub fn provider(self: *Self) EmbeddingProvider {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn embed(self: *Self, allocator: std.mem.Allocator, texts: []const []const u8) EmbeddingError![]Embedding {
        if (self.deinitialized) return error.ProviderDeinitialized;
        if (texts.len == 0) return allocator.alloc(Embedding, 0);

        const payload = try renderRequest(self.allocator, self.config.model, texts);
        defer self.allocator.free(payload);

        const url = try buildUrl(self.allocator, self.config.base_url);
        defer self.allocator.free(url);

        var headers: std.ArrayListUnmanaged(effects.HttpHeader) = .empty;
        defer headers.deinit(self.allocator);
        try headers.appendSlice(self.allocator, self.config.headers);
        try headers.appendSlice(self.allocator, &[_]effects.HttpHeader{
            .{ .name = "content-type", .value = "application/json" },
        });

        var response = try self.sendWithRetries(.{
            .method = .POST,
            .url = url,
            .headers = headers.items,
            .body = payload,
        });
        defer response.deinit(self.allocator);

        return parseResponse(allocator, response.body, texts.len);
    }

    pub fn deinit(self: *Self) void {
        self.deinitialized = true;
    }

    fn sendWithRetries(self: *Self, request: effects.HttpRequest) EmbeddingError!effects.HttpResponse {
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

    fn waitBeforeRetry(self: *Self, attempt: u32) void {
        const delay = retryDelayMs(self.config, attempt);
        if (delay == 0) return;
        if (self.config.clock) |clock| clock.sleepMs(delay);
    }

    fn embedErased(ptr: *anyopaque, allocator: std.mem.Allocator, texts: []const []const u8) EmbeddingError![]Embedding {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.embed(allocator, texts);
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

fn retryDelayMs(config: HttpEmbeddingConfig, attempt: u32) u64 {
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
    return std.fmt.allocPrint(allocator, "{s}/embeddings", .{trimmed});
}

fn renderRequest(allocator: std.mem.Allocator, model: []const u8, texts: []const []const u8) std.mem.Allocator.Error![]u8 {
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(allocator);

    try buffer.appendSlice(allocator, "{\"model\":");
    try buffer.print(allocator, "{f}", .{std.json.fmt(model, .{})});
    try buffer.appendSlice(allocator, ",\"input\":[");
    for (texts, 0..) |text, index| {
        if (index > 0) try buffer.append(allocator, ',');
        try buffer.print(allocator, "{f}", .{std.json.fmt(text, .{})});
    }
    try buffer.appendSlice(allocator, "]}");
    return buffer.toOwnedSlice(allocator);
}

fn parseResponse(allocator: std.mem.Allocator, body: []const u8, expected: usize) EmbeddingError![]Embedding {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidResponse,
    };
    const data = switch (root.get("data") orelse return error.InvalidResponse) {
        .array => |array| array,
        else => return error.InvalidResponse,
    };
    if (data.items.len != expected) return error.InvalidResponse;

    const seen = try allocator.alloc(bool, expected);
    defer allocator.free(seen);
    @memset(seen, false);

    const result = try allocator.alloc(Embedding, expected);
    errdefer {
        for (result, 0..) |item, index| {
            if (seen[index]) allocator.free(item.vector);
        }
        allocator.free(result);
    }
    // Initialise every slot so the errdefer never reads undefined memory.
    for (result) |*item| item.* = .{ .vector = &.{} };
    for (seen) |*flag| flag.* = false;

    for (data.items) |raw_item| {
        const item = switch (raw_item) {
            .object => |object| object,
            else => return error.InvalidResponse,
        };
        const index_value = switch (item.get("index") orelse return error.InvalidResponse) {
            .integer => |n| n,
            else => return error.InvalidResponse,
        };
        if (index_value < 0) return error.InvalidResponse;
        const index: usize = @intCast(index_value);
        if (index >= expected or seen[index]) return error.InvalidResponse;

        const vector_values = switch (item.get("embedding") orelse return error.InvalidResponse) {
            .array => |array| array,
            else => return error.InvalidResponse,
        };
        if (vector_values.items.len == 0) return error.InvalidResponse;

        const vector = try allocator.alloc(f32, vector_values.items.len);
        for (vector_values.items, 0..) |raw_number, vector_index| {
            vector[vector_index] = switch (raw_number) {
                .float => |value| @floatCast(value),
                .integer => |value| @floatFromInt(value),
                else => {
                    allocator.free(vector);
                    return error.InvalidResponse;
                },
            };
        }
        result[index] = .{ .vector = vector };
        seen[index] = true;
    }

    for (seen) |flag| {
        if (!flag) return error.InvalidResponse;
    }
    return result;
}

// ── Tests ────────────────────────────────────────────────────────────────────

fn dot(a: []const f32, b: []const f32) f32 {
    var total: f32 = 0;
    for (a, b) |x, y| total += x * y;
    return total;
}

test "hashing embeddings cluster related text" {
    var provider = try HashingEmbeddingProvider.init(std.testing.allocator, 64);
    defer provider.deinit();
    try std.testing.expectEqualStrings("hashing", provider.provider().name());

    const texts = [_][]const u8{
        "zig programming language memory safety",
        "zig memory safety and comptime",
        "python pandas dataframe notebook",
    };
    const embeddings = try provider.provider().embed(std.testing.allocator, &texts);
    defer freeEmbeddings(std.testing.allocator, embeddings);

    try std.testing.expectEqual(@as(usize, 3), embeddings.len);
    for (embeddings) |item| try std.testing.expectEqual(@as(usize, 64), item.vector.len);

    // Normalised vectors: self dot product is 1.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), dot(embeddings[0].vector, embeddings[0].vector), 0.001);
    const related = dot(embeddings[0].vector, embeddings[1].vector);
    const unrelated = dot(embeddings[0].vector, embeddings[2].vector);
    try std.testing.expect(related > unrelated);

    provider.deinit();
    try std.testing.expectError(error.ProviderDeinitialized, provider.provider().embed(std.testing.allocator, &texts));
    try std.testing.expectError(error.InvalidInput, HashingEmbeddingProvider.init(std.testing.allocator, 0));
}

const StubClient = struct {
    status: u16 = 200,
    body: []const u8 = "{}",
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
        return .{ .status_code = status, .body = try allocator.dupe(u8, self.body) };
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

test "http embedding provider parses out-of-order vectors" {
    var stub = StubClient{
        .body = "{\"data\":[{\"index\":1,\"embedding\":[0.5,-0.25]},{\"index\":0,\"embedding\":[1,2]}]}",
    };
    var provider = HttpEmbeddingProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1/", .model = "embed-test" },
    );

    const texts = [_][]const u8{ "first", "second" };
    const embeddings = try provider.provider().embed(std.testing.allocator, &texts);
    defer freeEmbeddings(std.testing.allocator, embeddings);

    try std.testing.expectEqual(@as(usize, 2), embeddings.len);
    try std.testing.expectEqual(@as(f32, 1), embeddings[0].vector[0]);
    try std.testing.expectEqual(@as(f32, 2), embeddings[0].vector[1]);
    try std.testing.expectEqual(@as(f32, 0.5), embeddings[1].vector[0]);
    try std.testing.expectEqual(@as(f32, -0.25), embeddings[1].vector[1]);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, stub.capturedBody(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("embed-test", parsed.value.object.get("model").?.string);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.object.get("input").?.array.items.len);

    try std.testing.expectEqualStrings("http-embeddings", provider.provider().name());
}

test "http embedding provider reports failures and retries transient errors" {
    var stub = StubClient{
        .body = "{\"data\":[{\"index\":0,\"embedding\":[0.1]}]}",
        .status_script = &.{ 503, 200 },
    };
    var provider = HttpEmbeddingProvider.init(
        std.testing.allocator,
        stubClient(&stub),
        .{ .base_url = "https://example.test/v1", .retries = 1, .retry_base_delay_ms = 0 },
    );
    const texts = [_][]const u8{"hi"};
    const ok = try provider.provider().embed(std.testing.allocator, &texts);
    defer freeEmbeddings(std.testing.allocator, ok);
    try std.testing.expectEqual(@as(usize, 2), stub.calls);

    var bad = StubClient{ .body = "{\"data\":[{\"index\":0,\"embedding\":[]}]}" };
    var bad_provider = HttpEmbeddingProvider.init(
        std.testing.allocator,
        stubClient(&bad),
        .{ .base_url = "https://example.test/v1", .retries = 0 },
    );
    try std.testing.expectError(error.InvalidResponse, bad_provider.provider().embed(std.testing.allocator, &texts));

    var error_stub = StubClient{ .status = 400 };
    var error_provider = HttpEmbeddingProvider.init(
        std.testing.allocator,
        stubClient(&error_stub),
        .{ .base_url = "https://example.test/v1", .retries = 0 },
    );
    try std.testing.expectError(error.HttpError, error_provider.provider().embed(std.testing.allocator, &texts));
    error_provider.deinit();
    try std.testing.expectError(error.ProviderDeinitialized, error_provider.provider().embed(std.testing.allocator, &texts));
}
