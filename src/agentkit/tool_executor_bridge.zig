//! Bridge between tooling (ToolRegistry + ToolRunner) and the agent runtime.
//!
//! `AgentRuntime` executes tool calls through `ToolExecutor`. This adapter maps a
//! model tool call (tool name + JSON arguments object) onto `ToolRunner.run`,
//! converts the JSON arguments into `ValidationField`s so the tool's declared
//! parameter schema is enforced, and applies a configurable `ToolPolicy`
//! (allowlist / denylist / host approval callback) before execution.

const std = @import("std");
const app = @import("../app/root.zig");
const core = @import("../core/root.zig");
const tooling = @import("../tooling/root.zig");
const runtime = @import("runtime.zig");

/// Gates applied to every tool call made through `AgentToolExecutor`.
///
/// `denied` wins over `allowed`; when `allowed` is non-null only listed tools
/// pass; `approve` (if set) is consulted last and can reject a call based on
/// the raw arguments JSON.
pub const ToolPolicy = struct {
    /// When non-null, only these tool ids may be called.
    allowed: ?[]const []const u8 = null,
    /// Tool ids that are always rejected.
    denied: []const []const u8 = &.{},
    /// Optional host approval hook; return `false` to reject the call.
    approve: ?ApprovalFn = null,
    approval_ctx: ?*anyopaque = null,

    pub const ApprovalFn = *const fn (ctx: ?*anyopaque, tool_name: []const u8, arguments_json: []const u8) bool;

    /// Whether a call is permitted by this policy.
    pub fn allows(self: ToolPolicy, tool_name: []const u8, arguments_json: []const u8) bool {
        for (self.denied) |id| {
            if (std.mem.eql(u8, id, tool_name)) return false;
        }
        if (self.allowed) |ids| {
            var found = false;
            for (ids) |id| {
                if (std.mem.eql(u8, id, tool_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        if (self.approve) |approve_fn| {
            if (!approve_fn(self.approval_ctx, tool_name, arguments_json)) return false;
        }
        return true;
    }
};

/// `ToolExecutor` backed by a `tooling.ToolRunner`.
///
/// The returned slice from `execute` is owned by the adapter and stays valid
/// until the next `execute` call or `deinit` (the agent runtime copies it
/// immediately).
pub const AgentToolExecutor = struct {
    allocator: std.mem.Allocator,
    runner: *tooling.ToolRunner,
    policy: ToolPolicy = .{},
    /// Authority used for `ToolRunner`'s authority check against the tool's
    /// declared authority. Defaults to `public` (only public tools callable);
    /// raise it when the agent is allowed to call operator/admin tools.
    authority: app.Authority = .public,
    source: app.RequestSource = .service,
    request_counter: u64 = 0,
    last_output: ?[]u8 = null,

    const Self = @This();

    const vtable = runtime.ToolExecutor.VTable{
        .execute = executeErased,
    };

    pub fn init(allocator: std.mem.Allocator, runner: *tooling.ToolRunner) Self {
        return .{ .allocator = allocator, .runner = runner };
    }

    pub fn initPolicy(allocator: std.mem.Allocator, runner: *tooling.ToolRunner, policy: ToolPolicy) Self {
        return .{ .allocator = allocator, .runner = runner, .policy = policy };
    }

    /// Expose the adapter through the erased `ToolExecutor` interface.
    pub fn executor(self: *Self) runtime.ToolExecutor {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn deinit(self: *Self) void {
        if (self.last_output) |output| self.allocator.free(output);
        self.last_output = null;
    }

    pub fn execute(self: *Self, tool_name: []const u8, arguments_json: []const u8) runtime.ToolExecutionError![]const u8 {
        if (!self.policy.allows(tool_name, arguments_json)) return error.ToolExecutionRejected;
        if (self.runner.registry.find(tool_name) == null) return error.ToolExecutionRejected;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const fields = parseArguments(arena.allocator(), arguments_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ToolExecutionRejected,
        };

        self.request_counter += 1;
        var id_buffer: [48]u8 = undefined;
        const request_id = std.fmt.bufPrint(&id_buffer, "agent-tool-{d}", .{self.request_counter}) catch "agent-tool";

        const result = self.runner.run(.{
            .tool_id = tool_name,
            .request = .{
                .request_id = request_id,
                .source = self.source,
                .authority = self.authority,
            },
            .params = fields,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ToolExecutionRejected,
        };

        self.allocator.free(result.tool_id);
        if (self.last_output) |old| self.allocator.free(old);
        self.last_output = result.output_json;
        return self.last_output.?;
    }

    pub fn executeErased(ptr: *anyopaque, tool_name: []const u8, arguments_json: []const u8) runtime.ToolExecutionError![]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        return self.execute(tool_name, arguments_json);
    }
};

const ArgumentError = error{ InvalidArguments, OutOfMemory };

fn parseArguments(allocator: std.mem.Allocator, arguments_json: []const u8) ArgumentError![]const core.validation.ValidationField {
    const trimmed = std.mem.trim(u8, arguments_json, " \t\r\n");
    if (trimmed.len == 0) return &.{};

    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArguments,
    };

    return switch (value) {
        .null => &.{},
        .object => |object| jsonObjectToFields(allocator, object),
        else => error.InvalidArguments,
    };
}

fn jsonObjectToFields(allocator: std.mem.Allocator, object: std.json.ObjectMap) ArgumentError![]const core.validation.ValidationField {
    const keys = object.keys();
    const fields = try allocator.alloc(core.validation.ValidationField, keys.len);
    for (keys, 0..) |key, index| {
        fields[index] = .{
            .key = key,
            .value = try jsonToValidationValue(allocator, object.get(key).?),
        };
    }
    return fields;
}

fn jsonToValidationValue(allocator: std.mem.Allocator, value: std.json.Value) ArgumentError!core.validation.ValidationValue {
    return switch (value) {
        .null => .null,
        .bool => |flag| .{ .boolean = flag },
        .integer => |number| .{ .integer = number },
        .float => |number| .{ .float = number },
        .number_string => |text| blk: {
            if (std.fmt.parseInt(i64, text, 10)) |number| break :blk .{ .integer = number } else |_| {}
            const number = std.fmt.parseFloat(f64, text) catch return error.InvalidArguments;
            break :blk .{ .float = number };
        },
        .string => |text| .{ .string = text },
        .array => |items| blk: {
            const values = try allocator.alloc(core.validation.ValidationValue, items.items.len);
            for (items.items, 0..) |item, index| {
                values[index] = try jsonToValidationValue(allocator, item);
            }
            break :blk .{ .array = values };
        },
        .object => |object| .{ .object = try jsonObjectToFields(allocator, object) },
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────

const effects = @import("../effects/root.zig");
const llm = @import("llm_provider.zig");

const TestTools = struct {
    var calls: usize = 0;

    fn weather(ctx: *const tooling.ToolContext) ![]u8 {
        calls += 1;
        const city = ctx.param("city").?.value.string;
        const days: i64 = if (ctx.param("days")) |field| switch (field.value) {
            .integer => |n| n,
            .float => |f| @intFromFloat(f),
            else => 1,
        } else 1;
        return std.fmt.allocPrint(ctx.allocator, "{{\"city\":\"{s}\",\"days\":{d},\"calls\":{d}}}", .{ city, days, calls });
    }

    fn admin(ctx: *const tooling.ToolContext) ![]u8 {
        return ctx.allocator.dupe(u8, "{\"admin\":true}");
    }
};

fn registerTools(registry: *tooling.ToolRegistry) !void {
    const weather_params = [_]core.validation.FieldDefinition{
        .{ .key = "city", .required = true, .value_kind = .string },
        .{ .key = "days", .required = false, .value_kind = .integer },
    };
    try registry.register(.{
        .id = "weather.get",
        .description = "current weather",
        .params = weather_params[0..],
        .native_handler = TestTools.weather,
    });
    try registry.register(.{
        .id = "admin.reset",
        .description = "admin only",
        .authority = .admin,
        .native_handler = TestTools.admin,
    });
}

fn alwaysReject(_: ?*anyopaque, tool_name: []const u8, arguments_json: []const u8) bool {
    _ = tool_name;
    return std.mem.indexOf(u8, arguments_json, "forbidden") == null;
}

test "agent tool executor runs registry tools and converts json arguments" {
    TestTools.calls = 0;
    var registry = tooling.ToolRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registerTools(&registry);

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = tooling.ToolRunner.init(std.testing.allocator, &registry, &effects_runtime, null, null, null);
    var adapter = AgentToolExecutor.init(std.testing.allocator, &runner);
    defer adapter.deinit();

    const first = try adapter.execute("weather.get", "{\"city\":\"Zagreb\"}");
    try std.testing.expectEqualStrings("{\"city\":\"Zagreb\",\"days\":1,\"calls\":1}", first);

    const second = try adapter.execute("weather.get", "{\"city\":\"Split\",\"days\":3}");
    try std.testing.expectEqualStrings("{\"city\":\"Split\",\"days\":3,\"calls\":2}", second);
    try std.testing.expectEqual(@as(usize, 2), TestTools.calls);
}

test "agent tool executor enforces policy and authority" {
    TestTools.calls = 0;
    var registry = tooling.ToolRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registerTools(&registry);

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = tooling.ToolRunner.init(std.testing.allocator, &registry, &effects_runtime, null, null, null);

    // Allowlist blocks tools that are not listed.
    var allowlisted = AgentToolExecutor.initPolicy(std.testing.allocator, &runner, .{
        .allowed = &.{"weather.get"},
    });
    defer allowlisted.deinit();
    try std.testing.expectError(error.ToolExecutionRejected, allowlisted.execute("admin.reset", "{}"));
    _ = try allowlisted.execute("weather.get", "{\"city\":\"Zagreb\"}");

    // Denylist wins over allowlist; approval hook can reject per call.
    var restricted = AgentToolExecutor.initPolicy(std.testing.allocator, &runner, .{
        .allowed = &.{ "weather.get", "admin.reset" },
        .denied = &.{"admin.reset"},
        .approve = alwaysReject,
    });
    defer restricted.deinit();
    try std.testing.expectError(error.ToolExecutionRejected, restricted.execute("admin.reset", "{}"));
    try std.testing.expectError(error.ToolExecutionRejected, restricted.execute("weather.get", "{\"city\":\"forbidden\"}"));
    _ = try restricted.execute("weather.get", "{\"city\":\"Allowed\"}");

    // Authority gate: public adapter cannot call an admin tool until raised.
    var authority = AgentToolExecutor.init(std.testing.allocator, &runner);
    defer authority.deinit();
    try std.testing.expectError(error.ToolExecutionRejected, authority.execute("admin.reset", "{}"));
    authority.authority = .admin;
    const admin_output = try authority.execute("admin.reset", "{}");
    try std.testing.expectEqualStrings("{\"admin\":true}", admin_output);
}

test "agent tool executor rejects unknown tools and malformed arguments" {
    var registry = tooling.ToolRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registerTools(&registry);

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = tooling.ToolRunner.init(std.testing.allocator, &registry, &effects_runtime, null, null, null);
    var adapter = AgentToolExecutor.init(std.testing.allocator, &runner);
    defer adapter.deinit();

    try std.testing.expectError(error.ToolExecutionRejected, adapter.execute("missing.tool", "{}"));
    try std.testing.expectError(error.ToolExecutionRejected, adapter.execute("weather.get", "not-json"));
    try std.testing.expectError(error.ToolExecutionRejected, adapter.execute("weather.get", "[1,2]"));
    try std.testing.expectError(error.ToolExecutionRejected, adapter.execute("weather.get", "{}"));
    try std.testing.expectError(error.ToolExecutionRejected, adapter.execute("weather.get", "{\"city\":\"Zagreb\",\"unknown\":1}"));
}

test "agent runtime uses the tooling bridge end to end" {
    TestTools.calls = 0;
    var registry = tooling.ToolRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registerTools(&registry);

    var effects_runtime = effects.EffectsRuntime.init(.{});
    var runner = tooling.ToolRunner.init(std.testing.allocator, &registry, &effects_runtime, null, null, null);
    var adapter = AgentToolExecutor.init(std.testing.allocator, &runner);
    defer adapter.deinit();

    const script = [_]@import("providers/echo.zig").ScriptedResponse{
        .{ .tool_calls = &.{.{
            .id = "call_1",
            .name = "weather.get",
            .arguments = "{\"city\":\"Zagreb\"}",
        }} },
        .{ .content = "It is sunny in Zagreb." },
    };
    var provider = @import("providers/echo.zig").EchoProvider.init(std.testing.allocator, &script);
    defer provider.deinit();

    var agent_runtime = runtime.AgentRuntime.init(std.testing.allocator, provider.provider(), .{
        .budget = .{ .max_iterations = 4 },
    });
    agent_runtime.setToolExecutor(adapter.executor());

    const messages = [_]llm.Message{
        .{ .role = .user, .content = "Weather in Zagreb?" },
    };
    var result = try agent_runtime.run(.{
        .model = "echo-test",
        .messages = messages[0..],
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("It is sunny in Zagreb.", result.content.?);
    try std.testing.expectEqual(@as(u32, 2), result.iterations);
    try std.testing.expectEqual(@as(usize, 1), result.tool_invocations.len);
    try std.testing.expectEqualStrings("weather.get", result.tool_invocations[0].tool_name);
    try std.testing.expect(std.mem.indexOf(u8, result.tool_invocations[0].result_json, "\"Zagreb\"") != null);
}
