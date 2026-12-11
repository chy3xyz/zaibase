const step_types = @import("step_types.zig");

pub const WorkflowDefinition = struct {
    id: []const u8,
    description: []const u8 = "",
    steps: []const step_types.WorkflowStep,
    /// When true, a failing step is recorded in the failure ledger and the
    /// workflow continues with the remaining steps (see WorkflowRunner).
    continue_on_error: bool = false,
};
