//! Progressive tool exposure for `AgentRuntime`.
//!
//! Sending every tool schema to the model on every call is expensive when a
//! product registers dozens of tools (for example an MCP registry). With
//! progressive exposure the runtime only sends a small set of *direct* tools
//! plus a `tool_search` discovery meta-tool; deferred tools stay hidden until
//! the model searches for them and activates the relevant schemas for the next
//! iteration. The mechanics are protocol-neutral and stay in the runtime; the
//! caller chooses which tools are direct.

const std = @import("std");
const llm = @import("llm_provider.zig");

/// Configuration for progressive tool exposure.
pub const ToolExposure = struct {
    /// Master switch. Disabled by default (all tools are sent every call).
    enabled: bool = false,
    /// Tool names exposed as top-level tools from the start. When `enabled`
    /// is true, every other tool from `AgentRunRequest.tools` becomes
    /// deferred and must be activated through `tool_search`.
    direct: []const []const u8 = &.{},
    /// Maximum number of deferred tools activated by one search call
    /// (clamped to at least 1).
    max_results: usize = 7,
    /// Name of the synthetic discovery meta-tool. Reserved while exposure is
    /// active (a real tool with this name is shadowed).
    search_tool_name: []const u8 = "tool_search",

    pub fn isDirect(self: ToolExposure, tool_name: []const u8) bool {
        for (self.direct) |name| {
            if (std.mem.eql(u8, name, tool_name)) return true;
        }
        return false;
    }
};

const search_description =
    "Discover and enable deferred tools. Call with {\"query\":\"keywords\"} to search; matching tools become available on the next turn. " ++
    "Use {\"operation\":\"list\"} to list deferred tools, or {\"operation\":\"get_schema\",\"tool\":\"<name>\"} to enable one exact tool.";

const search_parameters =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"operation\":{\"type\":\"string\",\"enum\":[\"search\",\"list\",\"get_schema\"]}," ++
    "\"query\":{\"type\":\"string\"}," ++
    "\"tool\":{\"type\":\"string\"}," ++
    "\"limit\":{\"type\":\"integer\",\"minimum\":1}" ++
    "},\"additionalProperties\":false}";

const max_list_description_bytes: usize = 120;

/// Per-run exposure state: owns the active set and the exposed schema list.
///
/// All exposed `ToolSchema` values borrow their name/description/schema
/// strings from the run's `AgentRunRequest.tools` (or from static constants
/// for the discovery tool), so those slices must outlive the state.
pub const ExposureState = struct {
    allocator: std.mem.Allocator,
    policy: ToolExposure,
    all: []const llm.ToolSchema,
    active: std.ArrayListUnmanaged(llm.ToolSchema) = .empty,
    exposed: std.ArrayListUnmanaged(llm.ToolSchema) = .empty,
    flags: []bool,
    search_schema: llm.ToolSchema,
    search_exposed: bool = false,

    const Self = @This();

    /// Build the initial active set (direct tools only).
    pub fn init(allocator: std.mem.Allocator, all: []const llm.ToolSchema, policy: ToolExposure) !Self {
        const flags = try allocator.alloc(bool, all.len);
        @memset(flags, false);
        const search_name = if (policy.search_tool_name.len > 0) policy.search_tool_name else "tool_search";
        var state = Self{
            .allocator = allocator,
            .policy = policy,
            .all = all,
            .flags = flags,
            .search_schema = .{
                .name = search_name,
                .description = search_description,
                .parameters_schema = search_parameters,
            },
        };
        errdefer state.deinit();

        for (all, 0..) |tool, index| {
            if (!policy.isDirect(tool.name)) continue;
            state.flags[index] = true;
            try state.active.append(allocator, tool);
        }
        try state.refreshExposed();
        return state;
    }

    pub fn deinit(self: *Self) void {
        self.active.deinit(self.allocator);
        self.exposed.deinit(self.allocator);
        self.allocator.free(self.flags);
        self.active = .empty;
        self.exposed = .empty;
        self.flags = &.{};
    }

    /// Tool schemas sent to the provider on the current iteration.
    pub fn tools(self: *const Self) []const llm.ToolSchema {
        return self.exposed.items;
    }

    /// True when `tool_name` is the currently exposed discovery meta-tool.
    pub fn isSearchCall(self: *const Self, tool_name: []const u8) bool {
        return self.search_exposed and std.mem.eql(u8, tool_name, self.search_schema.name);
    }

    /// Number of tools that are still deferred (not active).
    pub fn deferredCount(self: *const Self) usize {
        var count: usize = 0;
        for (self.flags) |flag| {
            if (!flag) count += 1;
        }
        return count;
    }

    fn refreshExposed(self: *Self) !void {
        self.exposed.clearRetainingCapacity();
        try self.exposed.appendSlice(self.allocator, self.active.items);
        self.search_exposed = self.deferredCount() > 0;
        if (self.search_exposed) try self.exposed.append(self.allocator, self.search_schema);
    }

    /// Handle a `tool_search` call and return a JSON result owned by
    /// `allocator`. Invalid arguments or unknown tools are reported as
    /// `{"error":"..."}` so the model can recover without aborting the run.
    pub fn handleSearch(
        self: *Self,
        allocator: std.mem.Allocator,
        arguments_json: []const u8,
    ) error{OutOfMemory}![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const trimmed = std.mem.trim(u8, arguments_json, " \t\r\n");
        var root_object: ?std.json.ObjectMap = null;
        if (trimmed.len > 0) {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return errorJson(allocator, "invalid_arguments"),
            };
            switch (parsed) {
                .object => |object| root_object = object,
                else => return errorJson(allocator, "invalid_arguments"),
            }
        }

        const operation = if (root_object) |object| blk: {
            if (object.get("operation")) |value| {
                break :blk switch (value) {
                    .string => |text| text,
                    else => return errorJson(allocator, "invalid_arguments"),
                };
            }
            if (object.get("tool") != null) break :blk "get_schema";
            if (object.get("query") != null) break :blk "search";
            break :blk "list";
        } else "list";

        const limit = if (root_object) |object| blk: {
            if (object.get("limit")) |value| {
                const raw = switch (value) {
                    .integer => |n| n,
                    else => return errorJson(allocator, "invalid_arguments"),
                };
                if (raw <= 0) return errorJson(allocator, "invalid_arguments");
                break :blk std.math.clamp(@as(usize, @intCast(raw)), 1, self.maxResults());
            }
            break :blk self.maxResults();
        } else self.maxResults();

        if (std.mem.eql(u8, operation, "list")) return self.handleList(allocator, arena, limit);
        if (std.mem.eql(u8, operation, "get_schema")) {
            const name = stringField(root_object, "tool") orelse return errorJson(allocator, "invalid_arguments");
            if (name.len == 0) return errorJson(allocator, "invalid_arguments");
            return self.handleGetSchema(allocator, arena, name);
        }
        if (std.mem.eql(u8, operation, "search")) {
            const query = stringField(root_object, "query") orelse return errorJson(allocator, "invalid_arguments");
            return self.handleQuery(allocator, arena, query, limit);
        }
        return errorJson(allocator, "unknown_operation");
    }

    fn maxResults(self: *const Self) usize {
        return if (self.policy.max_results == 0) 1 else self.policy.max_results;
    }

    fn handleList(self: *Self, allocator: std.mem.Allocator, arena: std.mem.Allocator, limit: usize) error{OutOfMemory}![]u8 {
        const Entry = struct { name: []const u8, description: []const u8 };
        var entries: std.ArrayListUnmanaged(Entry) = .empty;
        for (self.all, 0..) |tool, index| {
            if (self.flags[index]) continue;
            if (entries.items.len >= limit) break;
            try entries.append(arena, .{
                .name = tool.name,
                .description = truncateDescription(tool.description),
            });
        }
        const Payload = struct { tools: []const Entry, remaining: usize };
        const payload = Payload{ .tools = entries.items, .remaining = self.deferredCount() };
        return std.json.Stringify.valueAlloc(allocator, payload, .{});
    }

    fn handleGetSchema(self: *Self, allocator: std.mem.Allocator, arena: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]u8 {
        for (self.all, 0..) |tool, index| {
            if (!std.mem.eql(u8, tool.name, name)) continue;
            if (!self.flags[index]) {
                self.flags[index] = true;
                try self.active.append(self.allocator, tool);
                try self.refreshExposed();
            }
            const activated = try arena.alloc([]const u8, 1);
            activated[0] = tool.name;
            const Payload = struct { activated: []const []const u8, remaining: usize };
            return std.json.Stringify.valueAlloc(allocator, Payload{ .activated = activated, .remaining = self.deferredCount() }, .{});
        }
        return errorJson(allocator, "unknown_tool");
    }

    fn handleQuery(self: *Self, allocator: std.mem.Allocator, arena: std.mem.Allocator, query: []const u8, limit: usize) error{OutOfMemory}![]u8 {
        var terms: std.ArrayListUnmanaged([]const u8) = .empty;
        var iterator = std.mem.tokenizeAny(u8, query, " \t\r\n");
        while (iterator.next()) |term| try terms.append(arena, term);
        if (terms.items.len == 0) return errorJson(allocator, "invalid_arguments");

        var activated: std.ArrayListUnmanaged([]const u8) = .empty;
        var selected = try arena.alloc(bool, self.all.len);
        @memset(selected, false);
        while (activated.items.len < limit) {
            var best_index: ?usize = null;
            var best_score: u32 = 0;
            for (self.all, 0..) |tool, index| {
                if (self.flags[index] or selected[index]) continue;
                const score = scoreTool(tool, terms.items, query) orelse continue;
                if (best_index == null or score > best_score) {
                    best_index = index;
                    best_score = score;
                }
            }
            const chosen = best_index orelse break;
            selected[chosen] = true;
            self.flags[chosen] = true;
            try self.active.append(self.allocator, self.all[chosen]);
            try activated.append(arena, self.all[chosen].name);
        }
        if (activated.items.len > 0) try self.refreshExposed();

        const Payload = struct { activated: []const []const u8, remaining: usize };
        return std.json.Stringify.valueAlloc(allocator, Payload{ .activated = activated.items, .remaining = self.deferredCount() }, .{});
    }
};

fn stringField(object: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const map = object orelse return null;
    const value = map.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn scoreTool(tool: llm.ToolSchema, terms: []const []const u8, raw_query: []const u8) ?u32 {
    var score: u32 = 0;
    for (terms) |term| {
        var matched = false;
        if (containsIgnoreCase(tool.name, term)) {
            score += 10;
            matched = true;
        }
        if (containsIgnoreCase(tool.description, term)) {
            score += 2;
            matched = true;
        }
        if (!matched) return null;
    }
    if (std.ascii.eqlIgnoreCase(tool.name, raw_query)) score += 100;
    return score;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn truncateDescription(description: []const u8) []const u8 {
    if (description.len <= max_list_description_bytes) return description;
    var cut = max_list_description_bytes;
    while (cut > 0 and (description[cut] & 0xC0) == 0x80) cut -= 1;
    return description[0..cut];
}

fn errorJson(allocator: std.mem.Allocator, code: []const u8) error{OutOfMemory}![]u8 {
    const Payload = struct { @"error": []const u8 };
    return std.json.Stringify.valueAlloc(allocator, Payload{ .@"error" = code }, .{});
}

// ── Tests ────────────────────────────────────────────────────────────────────

const sample_tools = [_]llm.ToolSchema{
    .{ .name = "read_file", .description = "Read a file from disk", .parameters_schema = "{}" },
    .{ .name = "weather.get", .description = "Current weather for a city", .parameters_schema = "{}" },
    .{ .name = "shell.exec", .description = "Run a shell command", .parameters_schema = "{}" },
};

test "tool exposure starts with direct tools plus tool_search" {
    const policy = ToolExposure{ .enabled = true, .direct = &.{"read_file"} };
    var state = try ExposureState.init(std.testing.allocator, &sample_tools, policy);
    defer state.deinit();

    const exposed = state.tools();
    try std.testing.expectEqual(@as(usize, 2), exposed.len);
    try std.testing.expectEqualStrings("read_file", exposed[0].name);
    try std.testing.expectEqualStrings("tool_search", exposed[1].name);
    try std.testing.expectEqual(@as(usize, 2), state.deferredCount());
    try std.testing.expect(state.isSearchCall("tool_search"));
    try std.testing.expect(!state.isSearchCall("read_file"));
}

test "tool exposure search activates matching tools and removes search when exhausted" {
    const policy = ToolExposure{ .enabled = true, .direct = &.{"read_file"}, .max_results = 2 };
    var state = try ExposureState.init(std.testing.allocator, &sample_tools, policy);
    defer state.deinit();

    const search_result = try state.handleSearch(std.testing.allocator, "{\"query\":\"weather\"}");
    defer std.testing.allocator.free(search_result);
    try std.testing.expect(std.mem.indexOf(u8, search_result, "\"weather.get\"") != null);
    try std.testing.expectEqual(@as(usize, 3), state.tools().len);
    try std.testing.expect(std.mem.eql(u8, state.tools()[1].name, "weather.get"));

    const list_result = try state.handleSearch(std.testing.allocator, "{\"operation\":\"list\"}");
    defer std.testing.allocator.free(list_result);
    try std.testing.expect(std.mem.indexOf(u8, list_result, "shell.exec") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_result, "weather.get") == null);

    const schema_result = try state.handleSearch(std.testing.allocator, "{\"tool\":\"shell.exec\"}");
    defer std.testing.allocator.free(schema_result);
    // All deferred tools are now active, so the discovery tool disappears.
    try std.testing.expectEqual(@as(usize, 3), state.tools().len);
    try std.testing.expect(!state.isSearchCall("tool_search"));
    try std.testing.expect(std.mem.indexOf(u8, schema_result, "\"remaining\":0") != null);
}

test "tool exposure reports invalid arguments and unknown tools as json errors" {
    const policy = ToolExposure{ .enabled = true, .direct = &.{"read_file"} };
    var state = try ExposureState.init(std.testing.allocator, &sample_tools, policy);
    defer state.deinit();

    const invalid = try state.handleSearch(std.testing.allocator, "not json");
    defer std.testing.allocator.free(invalid);
    try std.testing.expectEqualStrings("{\"error\":\"invalid_arguments\"}", invalid);

    const missing = try state.handleSearch(std.testing.allocator, "{\"operation\":\"get_schema\",\"tool\":\"nope\"}");
    defer std.testing.allocator.free(missing);
    try std.testing.expectEqualStrings("{\"error\":\"unknown_tool\"}", missing);

    const unknown_op = try state.handleSearch(std.testing.allocator, "{\"operation\":\"explode\"}");
    defer std.testing.allocator.free(unknown_op);
    try std.testing.expectEqualStrings("{\"error\":\"unknown_operation\"}", unknown_op);
}

test "tool exposure with every tool direct does not add the search tool" {
    const policy = ToolExposure{ .enabled = true, .direct = &.{ "read_file", "weather.get", "shell.exec" } };
    var state = try ExposureState.init(std.testing.allocator, &sample_tools, policy);
    defer state.deinit();

    try std.testing.expectEqual(@as(usize, 3), state.tools().len);
    try std.testing.expect(!state.isSearchCall("tool_search"));
}
