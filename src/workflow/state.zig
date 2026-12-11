const std = @import("std");

pub const WorkflowStatus = enum {
    idle,
    running,
    succeeded,
    partial_succeeded,
    failed,

    pub fn asText(self: WorkflowStatus) []const u8 {
        return switch (self) {
            .idle => "idle",
            .running => "running",
            .succeeded => "succeeded",
            .partial_succeeded => "partial_succeeded",
            .failed => "failed",
        };
    }
};

/// A step that failed while the workflow was configured to continue.
pub const StepFailure = struct {
    index: usize,
    error_name: []u8,

    pub fn deinit(self: *StepFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.error_name);
    }
};

pub const WorkflowRunResult = struct {
    status: WorkflowStatus,
    completed_steps: usize,
    last_output_json: ?[]u8 = null,
    last_error_code: ?[]u8 = null,
    /// Steps that failed while the workflow continued after failures.
    failed: []StepFailure = &.{},

    pub fn deinit(self: *WorkflowRunResult, allocator: std.mem.Allocator) void {
        if (self.last_output_json) |value| allocator.free(value);
        if (self.last_error_code) |value| allocator.free(value);
        for (self.failed) |*failure| failure.deinit(allocator);
        allocator.free(self.failed);
    }
};
