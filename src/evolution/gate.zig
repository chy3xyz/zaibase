//! Deterministic promotion gate adapted from JiuwenSwarm's RSI
//! `continuous_two_stage_v2` policy.
//!
//! The gate is pure data and logic: callers supply frozen-baseline and
//! candidate scores for target and non-target cases, and the gate decides
//! whether a candidate change may be promoted. No model calls or I/O happen
//! here.
//!
//! Policy stages (see JiuwenSwarm `docs/zh/Harness.md`):
//! 1. Target gate: every target case must improve by more than
//!    `min_improvement` over the frozen baseline.
//! 2. Full evaluation (independent run): every target case must still improve,
//!    every non-target case must regress by at most
//!    `non_target_max_regression`, and the overall mean score must strictly
//!    increase.
//! 3. Evidence check: tool/skill/machine-verification evidence must pass and
//!    meet `min_evidence`.

const std = @import("std");

/// Thresholds and identity of a promotion policy. Keep the policy value with
/// a run so resumed or historical runs apply the same rules.
pub const Policy = struct {
    policy_version: []const u8 = "continuous_two_stage_v2",
    /// Minimum gain over the frozen baseline each target case must show in
    /// the first stage.
    min_improvement: f64 = 0.05,
    /// Maximum allowed regression on each non-target case in the full
    /// evaluation.
    non_target_max_regression: f64 = 0.05,
    /// Minimum number of passing evidence items (tool/skill calls, machine
    /// verification checks).
    min_evidence: usize = 0,
};

/// One case scored against the frozen baseline and the candidate.
pub const CaseComparison = struct {
    baseline: f64,
    candidate: f64,
};

/// Input for one promotion decision.
pub const Input = struct {
    /// First-stage evaluation on target cases.
    target_cases: []const CaseComparison,
    /// Independent full evaluation on target cases.
    full_target_cases: []const CaseComparison,
    /// Independent full evaluation on non-target cases.
    full_non_target_cases: []const CaseComparison = &.{},
    /// Number of passing evidence items collected for this candidate.
    evidence_count: usize = 0,
    /// False when tool/skill or machine-verification checks failed.
    evidence_passed: bool = true,
};

/// Which check produced the verdict, or `passed` when all checks passed.
pub const Stage = enum {
    target_gate,
    full_evaluation,
    evidence,
    passed,
};

/// Result of evaluating one candidate.
pub const Decision = struct {
    accepted: bool = false,
    stage: Stage = .target_gate,
    /// Static explanation of the verdict.
    reason: []const u8 = "",
    /// Mean candidate score over the full evaluation.
    score: f64 = 0.0,
    /// Mean baseline score over the full evaluation.
    baseline_score: f64 = 0.0,
    /// `score - baseline_score`.
    mean_delta: f64 = 0.0,
    /// Smallest target delta in the full evaluation.
    worst_target_delta: f64 = 0.0,
    /// Largest non-target regression (baseline - candidate) in the full
    /// evaluation; negative when all non-target cases improved.
    worst_non_target_regression: f64 = 0.0,
    policy_version: []const u8 = "continuous_two_stage_v2",
};

/// Two-stage promotion gate with JiuwenSwarm-compatible defaults.
pub const TwoStageGate = struct {
    policy: Policy = .{},

    const Self = @This();

    pub fn init(policy: Policy) Self {
        return .{ .policy = policy };
    }

    pub fn evaluate(self: *const Self, input: Input) Decision {
        var decision = Decision{ .policy_version = self.policy.policy_version };

        // Stage 1: every target case must clear the improvement threshold.
        if (input.target_cases.len == 0) {
            return self.reject(decision, .target_gate, "no target cases");
        }
        for (input.target_cases) |case| {
            if (!std.math.isFinite(case.baseline) or !std.math.isFinite(case.candidate)) {
                return self.reject(decision, .target_gate, "non-finite target score");
            }
            if (case.candidate - case.baseline <= self.policy.min_improvement) {
                return self.reject(decision, .target_gate, "target case below min improvement");
            }
        }

        // Stage 2: independent full evaluation.
        if (input.full_target_cases.len == 0) {
            return self.reject(decision, .full_evaluation, "no full-evaluation target cases");
        }
        var candidate_sum: f64 = 0.0;
        var baseline_sum: f64 = 0.0;
        var case_count: usize = 0;
        var worst_target: f64 = std.math.inf(f64);
        for (input.full_target_cases) |case| {
            if (!std.math.isFinite(case.baseline) or !std.math.isFinite(case.candidate)) {
                return self.reject(decision, .full_evaluation, "non-finite full-evaluation score");
            }
            const delta = case.candidate - case.baseline;
            if (delta <= 0.0) {
                return self.reject(decision, .full_evaluation, "target case regressed");
            }
            worst_target = @min(worst_target, delta);
            candidate_sum += case.candidate;
            baseline_sum += case.baseline;
            case_count += 1;
        }
        var worst_regression: f64 = -std.math.inf(f64);
        for (input.full_non_target_cases) |case| {
            if (!std.math.isFinite(case.baseline) or !std.math.isFinite(case.candidate)) {
                return self.reject(decision, .full_evaluation, "non-finite full-evaluation score");
            }
            const regression = case.baseline - case.candidate;
            if (regression > self.policy.non_target_max_regression) {
                return self.reject(decision, .full_evaluation, "non-target case regressed too far");
            }
            worst_regression = @max(worst_regression, regression);
            candidate_sum += case.candidate;
            baseline_sum += case.baseline;
            case_count += 1;
        }
        if (input.full_non_target_cases.len == 0) worst_regression = 0.0;

        const count_f: f64 = @floatFromInt(case_count);
        const candidate_mean = candidate_sum / count_f;
        const baseline_mean = baseline_sum / count_f;
        const mean_delta = candidate_mean - baseline_mean;
        decision.score = candidate_mean;
        decision.baseline_score = baseline_mean;
        decision.mean_delta = mean_delta;
        decision.worst_target_delta = worst_target;
        decision.worst_non_target_regression = worst_regression;

        if (mean_delta <= 0.0) {
            return self.reject(decision, .full_evaluation, "overall mean score did not improve");
        }

        // Stage 3: evidence check.
        if (!input.evidence_passed or input.evidence_count < self.policy.min_evidence) {
            return self.reject(decision, .evidence, "evidence check failed");
        }

        decision.accepted = true;
        decision.stage = .passed;
        decision.reason = "promoted";
        return decision;
    }

    fn reject(self: *const Self, decision: Decision, stage: Stage, reason: []const u8) Decision {
        _ = self;
        var rejected = decision;
        rejected.accepted = false;
        rejected.stage = stage;
        rejected.reason = reason;
        return rejected;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const target_cases = [_]CaseComparison{
    .{ .baseline = 0.50, .candidate = 0.60 },
    .{ .baseline = 0.70, .candidate = 0.80 },
};

test "promotion gate accepts a candidate that clears both stages" {
    const gate = TwoStageGate.init(.{});
    const decision = gate.evaluate(.{
        .target_cases = &target_cases,
        .full_target_cases = &target_cases,
        .full_non_target_cases = &.{.{ .baseline = 0.80, .candidate = 0.79 }},
        .evidence_count = 1,
    });

    try std.testing.expect(decision.accepted);
    try std.testing.expectEqual(Stage.passed, decision.stage);
    try std.testing.expectEqualStrings("promoted", decision.reason);
    try std.testing.expectApproxEqAbs(@as(f64, 0.73), decision.score, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.10), decision.worst_target_delta, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.01), decision.worst_non_target_regression, 0.0001);
    try std.testing.expectEqualStrings("continuous_two_stage_v2", decision.policy_version);
}

test "promotion gate rejects when target improvement does not exceed threshold" {
    // Use exactly representable scores so the strict boundary is tested
    // without binary floating-point noise.
    const gate = TwoStageGate.init(.{ .min_improvement = 0.125 });
    const boundary = [_]CaseComparison{.{ .baseline = 0.5, .candidate = 0.625 }};
    const decision = gate.evaluate(.{
        .target_cases = &boundary,
        .full_target_cases = &boundary,
    });

    try std.testing.expect(!decision.accepted);
    try std.testing.expectEqual(Stage.target_gate, decision.stage);
    try std.testing.expectEqualStrings("target case below min improvement", decision.reason);

    const improved = [_]CaseComparison{.{ .baseline = 0.5, .candidate = 0.75 }};
    try std.testing.expect(gate.evaluate(.{
        .target_cases = &improved,
        .full_target_cases = &improved,
    }).accepted);

    const default_gate = TwoStageGate.init(.{});
    const below_default = [_]CaseComparison{.{ .baseline = 0.5, .candidate = 0.54 }};
    const below = default_gate.evaluate(.{
        .target_cases = &below_default,
        .full_target_cases = &below_default,
    });
    try std.testing.expect(!below.accepted);
    try std.testing.expectEqual(Stage.target_gate, below.stage);
}

test "promotion gate rejects target regressions in the independent full evaluation" {
    const gate = TwoStageGate.init(.{});
    const full_targets = [_]CaseComparison{.{ .baseline = 0.50, .candidate = 0.49 }};
    const decision = gate.evaluate(.{
        .target_cases = &target_cases,
        .full_target_cases = &full_targets,
    });

    try std.testing.expect(!decision.accepted);
    try std.testing.expectEqual(Stage.full_evaluation, decision.stage);
    try std.testing.expectEqualStrings("target case regressed", decision.reason);
}

test "promotion gate enforces the non-target regression budget" {
    // 0.75 -> 0.703125 is a 0.046875 regression (exact in binary, below the
    // default 0.05 budget); 0.75 -> 0.6875 is 0.0625 and must be rejected.
    const gate = TwoStageGate.init(.{});
    const allowed = gate.evaluate(.{
        .target_cases = &target_cases,
        .full_target_cases = &target_cases,
        .full_non_target_cases = &.{.{ .baseline = 0.75, .candidate = 0.703125 }},
    });
    try std.testing.expect(allowed.accepted);
    try std.testing.expectApproxEqAbs(@as(f64, 0.046875), allowed.worst_non_target_regression, 0.0001);

    const rejected = gate.evaluate(.{
        .target_cases = &target_cases,
        .full_target_cases = &target_cases,
        .full_non_target_cases = &.{.{ .baseline = 0.75, .candidate = 0.6875 }},
    });
    try std.testing.expect(!rejected.accepted);
    try std.testing.expectEqual(Stage.full_evaluation, rejected.stage);
    try std.testing.expectEqualStrings("non-target case regressed too far", rejected.reason);

    // Equality at the budget boundary is allowed.
    const exact_gate = TwoStageGate.init(.{ .min_improvement = 0.0625, .non_target_max_regression = 0.0625 });
    const ok = exact_gate.evaluate(.{
        .target_cases = &.{.{ .baseline = 0.5, .candidate = 0.75 }},
        .full_target_cases = &.{.{ .baseline = 0.5, .candidate = 0.75 }},
        .full_non_target_cases = &.{.{ .baseline = 0.75, .candidate = 0.6875 }},
    });
    try std.testing.expect(ok.accepted);
}

test "promotion gate requires the overall mean to improve strictly" {
    const gate = TwoStageGate.init(.{ .min_improvement = 0.0625, .non_target_max_regression = 0.0625 });
    // One target gains 0.125 while two non-target cases each lose 0.0625:
    // every per-case check passes, but the overall mean delta is exactly 0.
    const decision = gate.evaluate(.{
        .target_cases = &.{.{ .baseline = 0.5, .candidate = 0.625 }},
        .full_target_cases = &.{.{ .baseline = 0.5, .candidate = 0.625 }},
        .full_non_target_cases = &.{
            .{ .baseline = 0.75, .candidate = 0.6875 },
            .{ .baseline = 0.75, .candidate = 0.6875 },
        },
    });

    try std.testing.expect(!decision.accepted);
    try std.testing.expectEqual(Stage.full_evaluation, decision.stage);
    try std.testing.expectEqualStrings("overall mean score did not improve", decision.reason);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), decision.mean_delta, 0.0001);
}

test "promotion gate checks evidence and rejects empty or non-finite inputs" {
    const gate = TwoStageGate.init(.{ .min_evidence = 2 });

    const too_little = gate.evaluate(.{
        .target_cases = &target_cases,
        .full_target_cases = &target_cases,
        .evidence_count = 1,
    });
    try std.testing.expect(!too_little.accepted);
    try std.testing.expectEqual(Stage.evidence, too_little.stage);
    try std.testing.expectEqualStrings("evidence check failed", too_little.reason);

    const failed_check = gate.evaluate(.{
        .target_cases = &target_cases,
        .full_target_cases = &target_cases,
        .evidence_count = 5,
        .evidence_passed = false,
    });
    try std.testing.expect(!failed_check.accepted);
    try std.testing.expectEqualStrings("evidence check failed", failed_check.reason);

    const enough_evidence = gate.evaluate(.{
        .target_cases = &target_cases,
        .full_target_cases = &target_cases,
        .evidence_count = 2,
    });
    try std.testing.expect(enough_evidence.accepted);

    const empty = gate.evaluate(.{
        .target_cases = &.{},
        .full_target_cases = &target_cases,
    });
    try std.testing.expect(!empty.accepted);
    try std.testing.expectEqualStrings("no target cases", empty.reason);

    const nan_cases = [_]CaseComparison{.{ .baseline = std.math.nan(f64), .candidate = 0.5 }};
    const nan_decision = gate.evaluate(.{
        .target_cases = &nan_cases,
        .full_target_cases = &target_cases,
    });
    try std.testing.expect(!nan_decision.accepted);
    try std.testing.expectEqualStrings("non-finite target score", nan_decision.reason);
}
