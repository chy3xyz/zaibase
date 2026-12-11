//! Demonstrates swarm coordination: several roles, one task, one consensus.

const std = @import("std");
const zaibase = @import("zaibase");

/// A scripted agent: in a real product this would wrap a provider call.
const ScriptedAgent = struct {
    role: []const u8,
    reply: []const u8,

    fn run(ptr: *anyopaque, ctx: *const zaibase.SwarmContext) anyerror![]u8 {
        const self: *ScriptedAgent = @ptrCast(@alignCast(ptr));

        // The blackboard is shared by every agent of the run.
        try ctx.blackboard.put("last_role", self.role);

        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *ScriptedAgent) zaibase.SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.*.io();

    var swarm = zaibase.Swarm.init(allocator);
    defer swarm.deinit();

    swarm.strategy = .fan_out;

    var planner = ScriptedAgent{ .role = "planner", .reply = "step 1: gather context" };
    var critic = ScriptedAgent{ .role = "critic", .reply = "step 2: challenge the plan" };
    try swarm.register(planner.agent());
    try swarm.register(critic.agent());

    var result = try swarm.run(.{
        .id = "swarm_demo_01",
        .instruction = "design a rollout plan",
    });
    defer result.deinit(allocator);

    for (result.outputs) |output| {
        try std.Io.File.stdout().writeStreamingAll(io, output.role);
        try std.Io.File.stdout().writeStreamingAll(io, ": ");
        try std.Io.File.stdout().writeStreamingAll(io, output.content);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    }

    if (result.consensus) |consensus| {
        try std.Io.File.stdout().writeStreamingAll(io, "consensus:\n");
        try std.Io.File.stdout().writeStreamingAll(io, consensus);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    }
}
