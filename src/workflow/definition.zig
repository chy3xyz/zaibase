const std = @import("std");
const core = @import("../core/root.zig");
const step_types = @import("step_types.zig");

pub const WorkflowDefinition = struct {
    id: []const u8,
    description: []const u8 = "",
    steps: []const step_types.WorkflowStep,
    /// When true, a failing step is recorded in the failure ledger and the
    /// workflow continues with the remaining steps (see WorkflowRunner).
    continue_on_error: bool = false,

    /// Deterministic 64-bit fingerprint of everything that changes what the
    /// workflow executes: the id, `continue_on_error` and every step
    /// (variant, method, params, argv, cwd, topic, payload, attempts, delay).
    ///
    /// Checkpoints record this fingerprint so a run never resumes into a
    /// definition that changed after the checkpoint was written. Descriptive
    /// metadata such as `description` is intentionally excluded.
    pub fn fingerprint(self: WorkflowDefinition) u64 {
        var hasher: Fnv1a = .{};
        hasher.field(self.id);
        hasher.byte(if (self.continue_on_error) 1 else 0);
        hasher.number(self.steps.len);
        for (self.steps) |step| hasher.step(step);
        return hasher.value;
    }
};

/// FNV-1a 64-bit hasher with length-prefixed fields so concatenated inputs
/// cannot collide (`"ab" + "c"` differs from `"a" + "bc"`).
const Fnv1a = struct {
    value: u64 = 0xcbf29ce484222325,

    fn byte(self: *Fnv1a, b: u8) void {
        self.value ^= b;
        self.value *%= 0x100000001b3;
    }

    fn bytes(self: *Fnv1a, data: []const u8) void {
        for (data) |b| self.byte(b);
    }

    fn number(self: *Fnv1a, n: u64) void {
        var v = n;
        for (0..8) |_| {
            self.byte(@truncate(v));
            v >>= 8;
        }
    }

    fn field(self: *Fnv1a, data: []const u8) void {
        self.number(data.len);
        self.bytes(data);
    }

    fn command(self: *Fnv1a, item: step_types.CommandStep) void {
        self.field(item.method);
        self.number(item.params.len);
        for (item.params) |param| {
            self.field(param.key);
            self.validationValue(param.value);
        }
    }

    fn shell(self: *Fnv1a, item: step_types.ShellStep) void {
        self.number(item.argv.len);
        for (item.argv) |arg| self.field(arg);
        if (item.cwd) |cwd| {
            self.byte(1);
            self.field(cwd);
        } else {
            self.byte(0);
        }
    }

    fn validationValue(self: *Fnv1a, value: core.validation.ValidationValue) void {
        switch (value) {
            .string => |text| {
                self.byte(1);
                self.field(text);
            },
            .integer => |n| {
                self.byte(2);
                self.number(@bitCast(n));
            },
            .boolean => |flag| {
                self.byte(3);
                self.byte(if (flag) 1 else 0);
            },
            .float => |f| {
                self.byte(4);
                self.number(@bitCast(f));
            },
            .object => |fields| {
                self.byte(5);
                self.number(fields.len);
                for (fields) |entry| {
                    self.field(entry.key);
                    self.validationValue(entry.value);
                }
            },
            .array => |items| {
                self.byte(6);
                self.number(items.len);
                for (items) |item| self.validationValue(item);
            },
            .null => self.byte(7),
        }
    }

    fn step(self: *Fnv1a, item: step_types.WorkflowStep) void {
        switch (item) {
            .command => |command_step| {
                self.byte(1);
                self.command(command_step);
            },
            .shell => |shell_step| {
                self.byte(2);
                self.shell(shell_step);
            },
            .emit_event => |event| {
                self.byte(3);
                self.field(event.topic);
                self.field(event.payload_json);
            },
            .retry => |retry| {
                self.byte(4);
                self.number(retry.attempts);
                self.number(retry.delay_ms);
                switch (retry.target) {
                    .command => |command_step| {
                        self.byte(1);
                        self.command(command_step);
                    },
                    .shell => |shell_step| {
                        self.byte(2);
                        self.shell(shell_step);
                    },
                }
            },
        }
    }
};

test "workflow definition fingerprint tracks executable fields only" {
    const steps_a = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.first" } },
        .{ .emit_event = .{ .topic = "demo.event", .payload_json = "{}" } },
    };
    const base: WorkflowDefinition = .{ .id = "wf", .description = "one", .steps = steps_a[0..] };

    // Description is metadata and must not change the fingerprint.
    const renamed: WorkflowDefinition = .{ .id = "wf", .description = "two", .steps = steps_a[0..] };
    try std.testing.expectEqual(base.fingerprint(), renamed.fingerprint());

    // Changing a step method changes the fingerprint even with the same arity.
    const steps_b = [_]step_types.WorkflowStep{
        .{ .command = .{ .method = "demo.second" } },
        .{ .emit_event = .{ .topic = "demo.event", .payload_json = "{}" } },
    };
    const changed: WorkflowDefinition = .{ .id = "wf", .steps = steps_b[0..] };
    try std.testing.expect(base.fingerprint() != changed.fingerprint());

    // Command params take part in the fingerprint.
    const param_a = [_]core.validation.ValidationField{.{ .key = "city", .value = .{ .string = "Zagreb" } }};
    const param_b = [_]core.validation.ValidationField{.{ .key = "city", .value = .{ .string = "Split" } }};
    const with_params_a = [_]step_types.WorkflowStep{.{ .command = .{ .method = "demo.weather", .params = param_a[0..] } }};
    const with_params_b = [_]step_types.WorkflowStep{.{ .command = .{ .method = "demo.weather", .params = param_b[0..] } }};
    const def_a: WorkflowDefinition = .{ .id = "wf", .steps = with_params_a[0..] };
    const def_b: WorkflowDefinition = .{ .id = "wf", .steps = with_params_b[0..] };
    try std.testing.expect(def_a.fingerprint() != def_b.fingerprint());

    // continue_on_error takes part too.
    const tolerant: WorkflowDefinition = .{ .id = "wf", .steps = steps_a[0..], .continue_on_error = true };
    try std.testing.expect(base.fingerprint() != tolerant.fingerprint());
}
