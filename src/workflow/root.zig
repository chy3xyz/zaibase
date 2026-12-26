const std = @import("std");

pub const MODULE_NAME = "workflow";
pub const definition = @import("definition.zig");
pub const step_types = @import("step_types.zig");
pub const runner = @import("runner.zig");
pub const state = @import("state.zig");
pub const checkpoint = @import("checkpoint.zig");

pub const WorkflowDefinition = definition.WorkflowDefinition;
pub const WorkflowStep = step_types.WorkflowStep;
pub const WorkflowStatus = state.WorkflowStatus;
pub const WorkflowRunResult = state.WorkflowRunResult;
pub const StepFailure = state.StepFailure;
pub const WorkflowRunner = runner.WorkflowRunner;
pub const WorkflowRunError = runner.WorkflowRunError;
pub const WorkflowSubmitError = runner.WorkflowSubmitError;
pub const WorkflowCheckpoint = checkpoint.WorkflowCheckpoint;
pub const WorkflowCheckpointStore = checkpoint.WorkflowCheckpointStore;
pub const MemoryCheckpointStore = checkpoint.MemoryCheckpointStore;
pub const FileCheckpointStore = checkpoint.FileCheckpointStore;

pub const ModuleStage = enum {
    scaffold,
    evolving,
    stable,
};

pub const MODULE_STAGE: ModuleStage = .evolving;

test {
    std.testing.refAllDecls(@This());
}

test "workflow scaffold exports are stable" {
    try std.testing.expectEqualStrings("workflow", MODULE_NAME);
    try std.testing.expect(MODULE_STAGE == .evolving);
    try std.testing.expectEqualStrings("succeeded", WorkflowStatus.succeeded.asText());
}
