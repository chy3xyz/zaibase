//! Deterministic pairwise adjudication and blind-review protocol helpers.
//!
//! This module is pure data and logic: it performs no model calls, file I/O,
//! prompting or process spawning. Callers provide parsed ballots, presentation
//! orders, check totals and body sizes; the gate validates them and returns a
//! verdict/report. PairingPlan computes deterministic A/B presentation orders:
//! odd-numbered judges get seeded orders, even-numbered judges mirror the
//! previous judge per case. Keeping the plan secret remains the caller's
//! responsibility; keyPathInsideOutput provides a pure lexical guard for
//! keeping the key path outside the judge-visible output directory.
//!
//! The rules are substrate-neutral: callers pass body sizes and a
//! metadata-only flag instead of embedding SKILL.md or version-name
//! assumptions. Factual claims from judges are only surfaced as
//! needs_fact_verification; they never alter the vote-based verdict.

const std = @import("std");

/// Dataset split of an evaluation case.
pub const EvalSplit = enum { dev, holdout };

/// One evaluation case. All text is borrowed from the caller.
pub const EvalCase = struct {
    id: []const u8,
    split: EvalSplit = .dev,
    /// Number of objective checks for this case. Zero means the case is
    /// judged only by preference votes.
    check_count: usize = 0,
};

/// Which hidden side is shown as label A to a judge.
pub const LabelOrder = enum {
    /// Label A shows the baseline, label B shows the candidate.
    baseline_as_a,
    /// Label A shows the candidate, label B shows the baseline.
    baseline_as_b,

    pub fn reverse(self: LabelOrder) LabelOrder {
        return switch (self) {
            .baseline_as_a => .baseline_as_b,
            .baseline_as_b => .baseline_as_a,
        };
    }
};

/// Preference written by a judge using the visible A/B labels or tie.
pub const BallotChoice = enum { label_a, label_b, tie };

/// Confidence of a non-tie preference. A tie ignores margin.
pub const BallotMargin = enum { none, clear, slight };

/// One test ballot from a judge. Check counts are screen-label counts
/// (A_checks_passed / B_checks_passed) and are required when the case has
/// checks. A non-blank fact_claim is surfaced for human verification.
pub const JudgeVote = struct {
    test_id: []const u8,
    prefer: BallotChoice,
    margin: BallotMargin = .none,
    a_checks_passed: ?f64 = null,
    b_checks_passed: ?f64 = null,
    fact_claim: []const u8 = "",
};

/// One judge's presentation orders and ballots. orders must be parallel to
/// the input cases; votes must contain exactly one ballot per case.
pub const JudgeSubmission = struct {
    orders: []const LabelOrder,
    votes: []const JudgeVote,
};

/// Which comparison phase the gate is adjudicating.
pub const PairwiseMode = enum {
    /// Bare baseline vs candidate; reports gain and dimension-8 score.
    baseline,
    /// Old baseline vs candidate on the dev split; reports keep/revert/pending.
    development,
    /// Baseline vs candidate on the holdout split; reports accept/reject.
    holdout,
};

/// Verdict of a pairwise round. Baseline mode has no verdict (null).
pub const PairwiseVerdict = enum { keep, revert, pending, accept, reject };

/// Overall comparison of the candidate against the baseline.
pub const PairwiseGain = enum { useful, harmful, mixed, no_difference };

/// Per-case result from the candidate's perspective.
pub const PairwiseCaseResult = enum { win, loss, tie };

/// Input for one deterministic pairwise adjudication.
pub const PairwiseInput = struct {
    /// Expected split of every case in cases.
    split: EvalSplit = .dev,
    /// Adjudication phase; selects which verdict table applies.
    mode: PairwiseMode = .development,
    cases: []const EvalCase,
    judges: []const JudgeSubmission,
    /// Body size of the baseline asset (excluding metadata), in bytes.
    baseline_body_bytes: usize = 0,
    /// Body size of the candidate asset (excluding metadata), in bytes.
    candidate_body_bytes: usize = 0,
    /// True when only metadata changed (for example a description). The
    /// development verdict becomes pending because output judging cannot
    /// assess routing changes; callers run a separate trigger test.
    metadata_only_change: bool = false,
};

/// Per-case summary produced by the gate. test_id is borrowed from input.
pub const PairwiseCaseOutcome = struct {
    test_id: []const u8,
    baseline_votes: usize = 0,
    candidate_votes: usize = 0,
    tie_votes: usize = 0,
    result: PairwiseCaseResult = .tie,
    /// Median check count across judges, null when the case has no checks.
    baseline_checks: ?f64 = null,
    candidate_checks: ?f64 = null,
    /// True when candidate median checks are below baseline median checks.
    check_regression: bool = false,
    fact_claim_count: usize = 0,
};

/// Result of a pairwise adjudication. cases owns one allocation and must be
/// released with deinit; test ids inside cases stay borrowed from input.
pub const PairwiseResult = struct {
    mode: PairwiseMode = .development,
    verdict: ?PairwiseVerdict = null,
    /// Static explanation of the verdict or baseline comparison.
    reason: []const u8 = "",
    gain: PairwiseGain = .no_difference,
    wins: usize = 0,
    ties: usize = 0,
    losses: usize = 0,
    /// True when more than one case exists and every cast vote across the
    /// round favors the same side.
    sweep: bool = false,
    has_checks: bool = false,
    /// Sum of per-case median baseline check counts.
    baseline_checks: f64 = 0,
    /// Sum of per-case median candidate check counts.
    candidate_checks: f64 = 0,
    /// Sum of declared check_count over all cases.
    total_checks: usize = 0,
    /// Baseline mode only: dimension-8 score (0-10) capped by gain.
    dimension8: ?u8 = null,
    /// Any case regressed on its median check count.
    check_regression: bool = false,
    fact_claim_count: usize = 0,
    /// Judges raised at least one non-blank fact_claim; verify before acting.
    needs_fact_verification: bool = false,
    cases: []PairwiseCaseOutcome = &.{},

    pub fn deinit(self: *PairwiseResult, allocator: std.mem.Allocator) void {
        if (self.cases.len > 0) allocator.free(self.cases);
        self.cases = &.{};
    }
};

/// Named errors for malformed pairwise inputs. Invalid ballots never produce
/// a partial verdict; the caller receives a specific error instead.
pub const PairwiseError = error{
    NoCases,
    InvalidCaseId,
    DuplicateCaseId,
    MismatchedSplit,
    ModeSplitMismatch,
    NoJudges,
    InvalidJudgeOrder,
    UnknownTestId,
    MissingBallot,
    DuplicateBallot,
    MissingMargin,
    InvalidCheckCount,
} || std.mem.Allocator.Error;

/// Deterministic pairwise gate (tally) implementing the blind-review rules.
pub const PairwiseGate = struct {
    /// Validate and adjudicate one round. Returns a named error for malformed
    /// cases, orders or ballots. All returned memory is owned by the caller
    /// via PairwiseResult.deinit.
    pub fn evaluate(allocator: std.mem.Allocator, input: PairwiseInput) PairwiseError!PairwiseResult {
        try validateCases(input.cases, input.split);
        if ((input.mode == .holdout) != (input.split == .holdout)) return error.ModeSplitMismatch;
        if (input.judges.len == 0) return error.NoJudges;

        for (input.judges) |judge| {
            if (judge.orders.len != input.cases.len) return error.InvalidJudgeOrder;
            for (judge.votes) |vote| {
                if (indexOfCase(input.cases, vote.test_id) == null) return error.UnknownTestId;
            }
        }

        const raw = try allocator.alloc(RawCase, input.cases.len);
        defer allocator.free(raw);

        const baseline_values = try allocator.alloc(f64, input.judges.len);
        defer allocator.free(baseline_values);
        const candidate_values = try allocator.alloc(f64, input.judges.len);
        defer allocator.free(candidate_values);

        for (input.cases, 0..) |case, case_index| {
            var current = RawCase{ .test_id = case.id };
            for (input.judges, 0..) |judge, judge_index| {
                const vote = try findExactlyOne(judge, case.id);
                try accumulateVote(
                    &current,
                    vote,
                    judge.orders[case_index],
                    case.check_count,
                    judge_index,
                    baseline_values,
                    candidate_values,
                );
            }
            if (case.check_count > 0) {
                sortAscending(baseline_values[0..input.judges.len]);
                sortAscending(candidate_values[0..input.judges.len]);
                const baseline_median = median(baseline_values[0..input.judges.len]);
                const candidate_median = median(candidate_values[0..input.judges.len]);
                current.baseline_checks = baseline_median;
                current.candidate_checks = candidate_median;
                current.check_regression = candidate_median < baseline_median;
            }
            raw[case_index] = current;
        }

        var total_cast: usize = 0;
        var total_baseline: usize = 0;
        var total_candidate: usize = 0;
        for (raw) |item| {
            total_cast += item.baseline_votes + item.candidate_votes + item.tie_votes;
            total_baseline += item.baseline_votes;
            total_candidate += item.candidate_votes;
        }
        const sweep = input.cases.len > 1 and
            (total_cast == total_baseline or total_cast == total_candidate);

        const outcomes = try allocator.alloc(PairwiseCaseOutcome, input.cases.len);
        errdefer allocator.free(outcomes);

        var result = PairwiseResult{
            .mode = input.mode,
            .cases = outcomes,
            .sweep = sweep,
        };

        var regressed = false;
        var has_checks = false;
        var baseline_checks: f64 = 0;
        var candidate_checks: f64 = 0;
        var total_checks: usize = 0;
        var fact_claims: usize = 0;

        for (raw, 0..) |item, case_index| {
            const total_votes = item.baseline_votes + item.candidate_votes + item.tie_votes;
            const candidate_majority = item.candidate_votes > total_votes / 2;
            const baseline_majority = !candidate_majority and item.baseline_votes > total_votes / 2;
            const decided = if (candidate_majority)
                (sweep or item.clear_candidate)
            else if (baseline_majority)
                (sweep or item.clear_baseline)
            else
                false;

            const outcome = PairwiseCaseOutcome{
                .test_id = item.test_id,
                .baseline_votes = item.baseline_votes,
                .candidate_votes = item.candidate_votes,
                .tie_votes = item.tie_votes,
                .result = if (!decided) .tie else if (candidate_majority) .win else .loss,
                .baseline_checks = item.baseline_checks,
                .candidate_checks = item.candidate_checks,
                .check_regression = item.check_regression,
                .fact_claim_count = item.fact_claim_count,
            };

            switch (outcome.result) {
                .win => result.wins += 1,
                .tie => result.ties += 1,
                .loss => result.losses += 1,
            }
            total_checks += input.cases[case_index].check_count;
            fact_claims += item.fact_claim_count;
            if (item.baseline_checks) |baseline_median| {
                has_checks = true;
                baseline_checks += baseline_median;
                candidate_checks += item.candidate_checks.?;
                if (item.check_regression) regressed = true;
            }
            outcomes[case_index] = outcome;
        }

        result.has_checks = has_checks;
        result.baseline_checks = baseline_checks;
        result.candidate_checks = candidate_checks;
        result.total_checks = total_checks;
        result.check_regression = regressed;
        result.fact_claim_count = fact_claims;
        result.needs_fact_verification = fact_claims > 0;

        const helped = result.wins > result.losses or
            (result.wins == result.losses and has_checks and candidate_checks > baseline_checks);
        result.gain = if (helped)
            .useful
        else if (result.losses > result.wins)
            .harmful
        else if (result.wins > 0)
            .mixed
        else
            .no_difference;

        switch (input.mode) {
            .baseline => {
                result.verdict = null;
                result.reason = "baseline comparison";
                result.dimension8 = computeDimension8(
                    helped,
                    result.wins,
                    result.losses,
                    result.ties,
                    has_checks,
                    total_checks,
                    candidate_checks,
                );
            },
            .development => {
                if (input.metadata_only_change) {
                    result.verdict = .pending;
                    result.reason = "metadata-only change requires trigger test";
                } else if (regressed) {
                    result.verdict = .revert;
                    result.reason = "check regression";
                } else if (result.wins > result.losses) {
                    result.verdict = .keep;
                    result.reason = "better";
                } else if (result.losses > result.wins) {
                    result.verdict = .revert;
                    result.reason = "worse";
                } else if (has_checks and candidate_checks > baseline_checks) {
                    result.verdict = .keep;
                    result.reason = "tie with more checks passed";
                } else if (input.candidate_body_bytes < input.baseline_body_bytes) {
                    result.verdict = .keep;
                    result.reason = "tie with shorter body";
                } else {
                    result.verdict = .revert;
                    result.reason = "tie without shorter body";
                }
            },
            .holdout => {
                if (result.losses > result.wins or regressed) {
                    result.verdict = .reject;
                    result.reason = if (regressed) "holdout check regression" else "holdout worse";
                } else {
                    result.verdict = .accept;
                    result.reason = "holdout did not regress";
                }
            },
        }

        return result;
    }
};

/// Named errors for building a deterministic pairing plan.
pub const PairingError = error{
    NoCases,
    InvalidCaseId,
    DuplicateCaseId,
    NoJudges,
} || std.mem.Allocator.Error;

/// Deterministic A/B presentation plan for a multi-judge blind review.
/// judges are numbered 1..judge_count in order; odd judges draw seeded random
/// orders per case and even judges mirror the previous judge per case.
pub const PairingPlan = struct {
    judge_count: usize = 0,
    case_count: usize = 0,
    seed: u64 = 0,
    orders: []LabelOrder = &.{},

    pub fn init(
        allocator: std.mem.Allocator,
        cases: []const EvalCase,
        judge_count: usize,
        seed: u64,
    ) PairingError!PairingPlan {
        if (cases.len == 0) return error.NoCases;
        if (judge_count == 0) return error.NoJudges;
        for (cases, 0..) |case, index| {
            if (case.id.len == 0) return error.InvalidCaseId;
            for (cases[0..index]) |previous| {
                if (std.mem.eql(u8, previous.id, case.id)) return error.DuplicateCaseId;
            }
        }

        const total = std.math.mul(usize, judge_count, cases.len) catch return error.OutOfMemory;
        const orders = try allocator.alloc(LabelOrder, total);
        errdefer allocator.free(orders);

        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var judge_index: usize = 0;
        while (judge_index < judge_count) : (judge_index += 1) {
            const base = judge_index * cases.len;
            if (judge_index % 2 == 1) {
                const previous_base = (judge_index - 1) * cases.len;
                for (0..cases.len) |case_index| {
                    orders[base + case_index] = orders[previous_base + case_index].reverse();
                }
            } else {
                for (0..cases.len) |case_index| {
                    orders[base + case_index] = if (random.uintLessThan(u8, 2) == 0)
                        .baseline_as_a
                    else
                        .baseline_as_b;
                }
            }
        }

        return .{
            .judge_count = judge_count,
            .case_count = cases.len,
            .seed = seed,
            .orders = orders,
        };
    }

    pub fn deinit(self: *PairingPlan, allocator: std.mem.Allocator) void {
        if (self.orders.len > 0) allocator.free(self.orders);
        self.orders = &.{};
    }

    /// Presentation order for one judge/case pair, or null when out of range.
    pub fn orderFor(self: *const PairingPlan, judge_index: usize, case_index: usize) ?LabelOrder {
        if (judge_index >= self.judge_count or case_index >= self.case_count) return null;
        return self.orders[judge_index * self.case_count + case_index];
    }
};

/// Pure lexical guard for blind-review layout: returns true when key_path
/// resolves (lexically, without following symlinks) to out_dir or lies inside
/// it, meaning judges reading out_dir could see the key. Dot and dot-dot
/// components are resolved by std.fs.path.resolveAlloc; symlink resolution
/// and platform-specific case folding remain the caller's responsibility.
/// Both paths must be in the same lexical form (for example both absolute):
/// relative paths are not resolved against the current working directory.
pub fn keyPathInsideOutput(
    allocator: std.mem.Allocator,
    out_dir: []const u8,
    key_path: []const u8,
) std.mem.Allocator.Error!bool {
    const resolved_out = try std.fs.path.resolveAlloc(allocator, &.{out_dir});
    defer allocator.free(resolved_out);
    const resolved_key = try std.fs.path.resolveAlloc(allocator, &.{key_path});
    defer allocator.free(resolved_key);
    return pathContains(resolved_out, resolved_key);
}

fn pathContains(resolved_dir: []const u8, resolved_path: []const u8) bool {
    if (std.mem.eql(u8, resolved_dir, resolved_path)) return true;
    if (resolved_dir.len == 0) return false;
    if (!std.mem.startsWith(u8, resolved_path, resolved_dir)) return false;
    if (resolved_dir[resolved_dir.len - 1] == std.fs.path.sep) return true;
    return resolved_path.len > resolved_dir.len and
        resolved_path[resolved_dir.len] == std.fs.path.sep;
}

const RawCase = struct {
    test_id: []const u8,
    baseline_votes: usize = 0,
    candidate_votes: usize = 0,
    tie_votes: usize = 0,
    clear_baseline: bool = false,
    clear_candidate: bool = false,
    baseline_checks: ?f64 = null,
    candidate_checks: ?f64 = null,
    check_regression: bool = false,
    fact_claim_count: usize = 0,
};

fn validateCases(cases: []const EvalCase, split: EvalSplit) PairwiseError!void {
    if (cases.len == 0) return error.NoCases;
    for (cases, 0..) |case, index| {
        if (case.id.len == 0) return error.InvalidCaseId;
        if (case.split != split) return error.MismatchedSplit;
        for (cases[0..index]) |previous| {
            if (std.mem.eql(u8, previous.id, case.id)) return error.DuplicateCaseId;
        }
    }
}

fn indexOfCase(cases: []const EvalCase, test_id: []const u8) ?usize {
    for (cases, 0..) |case, index| {
        if (std.mem.eql(u8, case.id, test_id)) return index;
    }
    return null;
}

fn findExactlyOne(judge: JudgeSubmission, test_id: []const u8) PairwiseError!JudgeVote {
    var found: ?JudgeVote = null;
    for (judge.votes) |vote| {
        if (!std.mem.eql(u8, vote.test_id, test_id)) continue;
        if (found != null) return error.DuplicateBallot;
        found = vote;
    }
    return found orelse error.MissingBallot;
}

fn isValidCheckCount(value: f64, limit: f64) bool {
    return std.math.isFinite(value) and value >= 0.0 and value <= limit;
}

fn accumulateVote(
    current: *RawCase,
    vote: JudgeVote,
    order: LabelOrder,
    check_count: usize,
    judge_index: usize,
    baseline_values: []f64,
    candidate_values: []f64,
) PairwiseError!void {
    const a_is_baseline = order == .baseline_as_a;
    switch (vote.prefer) {
        .tie => current.tie_votes += 1,
        .label_a, .label_b => {
            if (vote.margin == .none) return error.MissingMargin;
            const chosen_is_baseline = if (vote.prefer == .label_a) a_is_baseline else !a_is_baseline;
            if (chosen_is_baseline) {
                current.baseline_votes += 1;
                if (vote.margin == .clear) current.clear_baseline = true;
            } else {
                current.candidate_votes += 1;
                if (vote.margin == .clear) current.clear_candidate = true;
            }
        },
    }

    if (check_count > 0) {
        const a_checks = vote.a_checks_passed orelse return error.InvalidCheckCount;
        const b_checks = vote.b_checks_passed orelse return error.InvalidCheckCount;
        const limit: f64 = @floatFromInt(check_count);
        if (!isValidCheckCount(a_checks, limit) or !isValidCheckCount(b_checks, limit)) {
            return error.InvalidCheckCount;
        }
        if (a_is_baseline) {
            baseline_values[judge_index] = a_checks;
            candidate_values[judge_index] = b_checks;
        } else {
            baseline_values[judge_index] = b_checks;
            candidate_values[judge_index] = a_checks;
        }
    }

    if (std.mem.trim(u8, vote.fact_claim, " \t\r\n").len > 0) {
        current.fact_claim_count += 1;
    }
}

fn sortAscending(values: []f64) void {
    var index: usize = 1;
    while (index < values.len) : (index += 1) {
        const key = values[index];
        var position = index;
        while (position > 0 and values[position - 1] > key) : (position -= 1) {
            values[position] = values[position - 1];
        }
        values[position] = key;
    }
}

fn median(values: []const f64) f64 {
    if (values.len == 0) return 0;
    const middle = values.len / 2;
    if (values.len % 2 == 1) return values[middle];
    return (values[middle - 1] + values[middle]) / 2.0;
}

fn roundHalfEven(value: f64) f64 {
    const floor = @floor(value);
    const fraction = value - floor;
    if (fraction < 0.5) return floor;
    if (fraction > 0.5) return floor + 1.0;
    return if (@mod(floor, 2.0) == 0.0) floor else floor + 1.0;
}

fn computeDimension8(
    helped: bool,
    wins: usize,
    losses: usize,
    ties: usize,
    has_checks: bool,
    total_checks: usize,
    candidate_checks: f64,
) u8 {
    if (total_checks > 0 and has_checks) {
        const cap: f64 = if (losses > wins) 3.0 else if (helped) 10.0 else 6.0;
        const fraction = candidate_checks / @as(f64, @floatFromInt(total_checks)) * 10.0;
        const capped = @min(cap, @max(0.0, roundHalfEven(fraction)));
        return @intFromFloat(capped);
    }
    if (losses > wins) return 2;
    if (wins <= losses) return 5;
    if (ties > 0 or losses > 0) return 8;
    return 10;
}

// ── Tests ────────────────────────────────────────────────────────────────

test "pairing plan is deterministic and mirrors order for even judges" {
    const cases = [_]EvalCase{
        .{ .id = "dev-1" },
        .{ .id = "dev-2" },
        .{ .id = "dev-3" },
    };
    var first = try PairingPlan.init(std.testing.allocator, &cases, 4, 0x1234_5678);
    defer first.deinit(std.testing.allocator);
    var second = try PairingPlan.init(std.testing.allocator, &cases, 4, 0x1234_5678);
    defer second.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), first.judge_count);
    for (0..4) |judge_index| {
        for (0..cases.len) |case_index| {
            const order = first.orderFor(judge_index, case_index).?;
            try std.testing.expectEqual(order, second.orderFor(judge_index, case_index).?);
        }
    }

    var pair: usize = 0;
    while (pair < 2) : (pair += 1) {
        const odd = pair * 2;
        const even = odd + 1;
        for (0..cases.len) |case_index| {
            const previous = first.orderFor(odd, case_index).?;
            const reversed = first.orderFor(even, case_index).?;
            try std.testing.expectEqual(previous.reverse(), reversed);
        }
    }

    try std.testing.expect(first.orderFor(4, 0) == null);
    try std.testing.expect(first.orderFor(0, cases.len) == null);
}

test "pairing plan varies with seed and rejects invalid input" {
    const cases = [_]EvalCase{
        .{ .id = "t1" },
        .{ .id = "t2" },
        .{ .id = "t3" },
        .{ .id = "t4" },
    };
    var saw_baseline_a = false;
    var saw_baseline_b = false;
    var saw_difference = false;

    var seed: u64 = 1;
    while (seed <= 16) : (seed += 1) {
        var plan = try PairingPlan.init(std.testing.allocator, &cases, 2, seed);
        defer plan.deinit(std.testing.allocator);
        for (0..cases.len) |case_index| {
            const order = plan.orderFor(0, case_index).?;
            if (order == .baseline_as_a) saw_baseline_a = true else saw_baseline_b = true;
        }
        if (seed > 1) {
            var previous = try PairingPlan.init(std.testing.allocator, &cases, 2, seed - 1);
            defer previous.deinit(std.testing.allocator);
            for (0..cases.len) |case_index| {
                if (plan.orderFor(0, case_index).? != previous.orderFor(0, case_index).?) {
                    saw_difference = true;
                }
            }
        }
    }
    try std.testing.expect(saw_baseline_a);
    try std.testing.expect(saw_baseline_b);
    try std.testing.expect(saw_difference);

    try std.testing.expectError(error.NoCases, PairingPlan.init(std.testing.allocator, &.{}, 2, 1));
    try std.testing.expectError(error.NoJudges, PairingPlan.init(std.testing.allocator, &cases, 0, 1));
    const empty_id = [_]EvalCase{.{ .id = "" }};
    try std.testing.expectError(error.InvalidCaseId, PairingPlan.init(std.testing.allocator, &empty_id, 1, 1));
    const duplicate = [_]EvalCase{
        .{ .id = "t1" },
        .{ .id = "t1" },
    };
    try std.testing.expectError(error.DuplicateCaseId, PairingPlan.init(std.testing.allocator, &duplicate, 1, 1));
}

test "pairwise gate keeps clear wins and reports case outcomes" {
    const cases = [_]EvalCase{
        .{ .id = "dev-1", .check_count = 2 },
        .{ .id = "dev-2", .check_count = 2 },
    };
    const judge_one_votes = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_b, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 },
        .{ .test_id = "dev-2", .prefer = .label_b, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 2 },
    };
    const judge_two_votes = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 },
        .{ .test_id = "dev-2", .prefer = .label_a, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 2 },
    };
    const judges = [_]JudgeSubmission{
        .{ .orders = &.{ .baseline_as_a, .baseline_as_a }, .votes = &judge_one_votes },
        .{ .orders = &.{ .baseline_as_b, .baseline_as_b }, .votes = &judge_two_votes },
    };

    var result = try PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .dev,
        .mode = .development,
        .cases = &cases,
        .judges = &judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 100,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(PairwiseVerdict.keep, result.verdict.?);
    try std.testing.expectEqualStrings("better", result.reason);
    try std.testing.expectEqual(PairwiseGain.useful, result.gain);
    try std.testing.expect(result.sweep);
    try std.testing.expectEqual(@as(usize, 2), result.wins);
    try std.testing.expectEqual(@as(usize, 0), result.ties);
    try std.testing.expectEqual(@as(usize, 0), result.losses);
    try std.testing.expect(result.has_checks);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), result.baseline_checks, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), result.candidate_checks, 0.0001);
    try std.testing.expect(result.dimension8 == null);
    try std.testing.expectEqual(@as(usize, 2), result.cases.len);
    try std.testing.expectEqual(PairwiseCaseResult.win, result.cases[0].result);
    try std.testing.expectEqual(@as(usize, 2), result.cases[0].candidate_votes);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), result.cases[1].baseline_checks.?, 0.0001);
}

test "pairwise gate keeps on vote tie with more checks passed" {
    const cases = [_]EvalCase{.{ .id = "dev-1", .check_count = 3 }};
    const judge_one_votes = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 }};
    const judge_two_votes = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 }};
    const judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &judge_one_votes },
        .{ .orders = &.{.baseline_as_b}, .votes = &judge_two_votes },
    };

    var result = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 100,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(PairwiseVerdict.keep, result.verdict.?);
    try std.testing.expectEqualStrings("tie with more checks passed", result.reason);
    try std.testing.expectEqual(PairwiseGain.useful, result.gain);
    try std.testing.expectEqual(@as(usize, 1), result.ties);
    try std.testing.expect(result.has_checks);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), result.baseline_checks, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), result.candidate_checks, 0.0001);
}

test "pairwise gate uses third-vote medians for check counts" {
    const cases = [_]EvalCase{.{ .id = "dev-1", .check_count = 3 }};
    const votes_one = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .tie, .a_checks_passed = 1, .b_checks_passed = 3 }};
    const votes_two = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .tie, .a_checks_passed = 2, .b_checks_passed = 3 }};
    const votes_three = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .tie, .a_checks_passed = 3, .b_checks_passed = 3 }};
    const judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &votes_one },
        .{ .orders = &.{.baseline_as_a}, .votes = &votes_two },
        .{ .orders = &.{.baseline_as_a}, .votes = &votes_three },
    };

    var result = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 100,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(PairwiseVerdict.keep, result.verdict.?);
    try std.testing.expectEqualStrings("tie with more checks passed", result.reason);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), result.baseline_checks, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), result.candidate_checks, 0.0001);
}

test "pairwise gate tie keeps only when candidate body is shorter" {
    const cases = [_]EvalCase{.{ .id = "dev-1" }};
    const votes_one = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .tie }};
    const votes_two = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .tie }};
    const judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &votes_one },
        .{ .orders = &.{.baseline_as_b}, .votes = &votes_two },
    };

    var shorter = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &judges,
        .baseline_body_bytes = 120,
        .candidate_body_bytes = 100,
    });
    defer shorter.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseVerdict.keep, shorter.verdict.?);
    try std.testing.expectEqualStrings("tie with shorter body", shorter.reason);
    try std.testing.expectEqual(PairwiseGain.no_difference, shorter.gain);
    try std.testing.expectEqual(@as(usize, 1), shorter.ties);

    var equal = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 100,
    });
    defer equal.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseVerdict.revert, equal.verdict.?);
    try std.testing.expectEqualStrings("tie without shorter body", equal.reason);

    var longer = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 120,
    });
    defer longer.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseVerdict.revert, longer.verdict.?);
    try std.testing.expectEqualStrings("tie without shorter body", longer.reason);
}

test "pairwise gate ignores slight-only votes unless every vote sweeps to one side" {
    const two_cases = [_]EvalCase{
        .{ .id = "dev-1" },
        .{ .id = "dev-2" },
    };
    const sweep_one = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_b, .margin = .slight },
        .{ .test_id = "dev-2", .prefer = .label_b, .margin = .slight },
    };
    const sweep_two = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_a, .margin = .slight },
        .{ .test_id = "dev-2", .prefer = .label_a, .margin = .slight },
    };
    const sweep_judges = [_]JudgeSubmission{
        .{ .orders = &.{ .baseline_as_a, .baseline_as_a }, .votes = &sweep_one },
        .{ .orders = &.{ .baseline_as_b, .baseline_as_b }, .votes = &sweep_two },
    };

    var swept = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &two_cases,
        .judges = &sweep_judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 100,
    });
    defer swept.deinit(std.testing.allocator);
    try std.testing.expect(swept.sweep);
    try std.testing.expectEqual(@as(usize, 2), swept.wins);
    try std.testing.expectEqual(PairwiseVerdict.keep, swept.verdict.?);
    try std.testing.expectEqualStrings("better", swept.reason);

    const one_case = [_]EvalCase{.{ .id = "dev-1" }};
    const one_votes = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .label_b, .margin = .slight }};
    const two_votes = [_]JudgeVote{.{ .test_id = "dev-1", .prefer = .label_a, .margin = .slight }};
    const single_judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &one_votes },
        .{ .orders = &.{.baseline_as_b}, .votes = &two_votes },
    };
    var single = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &one_case,
        .judges = &single_judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 100,
    });
    defer single.deinit(std.testing.allocator);
    try std.testing.expect(!single.sweep);
    try std.testing.expectEqual(@as(usize, 0), single.wins);
    try std.testing.expectEqual(@as(usize, 1), single.ties);
    try std.testing.expectEqual(PairwiseVerdict.revert, single.verdict.?);
    try std.testing.expectEqualStrings("tie without shorter body", single.reason);
}

test "pairwise gate reverts on check regression and surfaces fact claims" {
    const cases = [_]EvalCase{.{ .id = "dev-1", .check_count = 3 }};
    const judge_one_votes = [_]JudgeVote{.{
        .test_id = "dev-1",
        .prefer = .label_b,
        .margin = .clear,
        .a_checks_passed = 3,
        .b_checks_passed = 2,
        .fact_claim = " cited file missing ",
    }};
    const judge_two_votes = [_]JudgeVote{.{
        .test_id = "dev-1",
        .prefer = .label_a,
        .margin = .clear,
        .a_checks_passed = 2,
        .b_checks_passed = 3,
        .fact_claim = " \t ",
    }};
    const judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &judge_one_votes },
        .{ .orders = &.{.baseline_as_b}, .votes = &judge_two_votes },
    };

    var result = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &judges,
        .baseline_body_bytes = 100,
        .candidate_body_bytes = 100,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(PairwiseVerdict.revert, result.verdict.?);
    try std.testing.expectEqualStrings("check regression", result.reason);
    try std.testing.expect(result.check_regression);
    try std.testing.expectEqual(@as(usize, 1), result.wins);
    try std.testing.expectEqual(PairwiseGain.useful, result.gain);
    try std.testing.expect(result.needs_fact_verification);
    try std.testing.expectEqual(@as(usize, 1), result.fact_claim_count);
    try std.testing.expectEqual(@as(usize, 1), result.cases[0].fact_claim_count);

    var metadata_only = try PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &judges,
        .metadata_only_change = true,
    });
    defer metadata_only.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseVerdict.pending, metadata_only.verdict.?);
    try std.testing.expectEqualStrings("metadata-only change requires trigger test", metadata_only.reason);
    try std.testing.expect(metadata_only.check_regression);
}

test "pairwise holdout mode accepts passes and rejects worse or regressed candidates" {
    const cases = [_]EvalCase{.{ .id = "holdout-1", .split = .holdout, .check_count = 2 }};

    const tie_one = [_]JudgeVote{.{ .test_id = "holdout-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 1 }};
    const tie_two = [_]JudgeVote{.{ .test_id = "holdout-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 1 }};
    const accepted_judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &tie_one },
        .{ .orders = &.{.baseline_as_b}, .votes = &tie_two },
    };
    var accepted = try PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .holdout,
        .mode = .holdout,
        .cases = &cases,
        .judges = &accepted_judges,
    });
    defer accepted.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseVerdict.accept, accepted.verdict.?);
    try std.testing.expectEqualStrings("holdout did not regress", accepted.reason);

    const baseline_one = [_]JudgeVote{.{ .test_id = "holdout-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 1 }};
    const baseline_two = [_]JudgeVote{.{ .test_id = "holdout-1", .prefer = .label_b, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 1 }};
    const worse_judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &baseline_one },
        .{ .orders = &.{.baseline_as_b}, .votes = &baseline_two },
    };
    var worse = try PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .holdout,
        .mode = .holdout,
        .cases = &cases,
        .judges = &worse_judges,
    });
    defer worse.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseVerdict.reject, worse.verdict.?);
    try std.testing.expectEqualStrings("holdout worse", worse.reason);
    try std.testing.expectEqual(@as(usize, 1), worse.losses);

    const regress_one = [_]JudgeVote{.{ .test_id = "holdout-1", .prefer = .label_b, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 }};
    const regress_two = [_]JudgeVote{.{ .test_id = "holdout-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 }};
    const regressed_judges = [_]JudgeSubmission{
        .{ .orders = &.{.baseline_as_a}, .votes = &regress_one },
        .{ .orders = &.{.baseline_as_b}, .votes = &regress_two },
    };
    var regressed = try PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .holdout,
        .mode = .holdout,
        .cases = &cases,
        .judges = &regressed_judges,
    });
    defer regressed.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseVerdict.reject, regressed.verdict.?);
    try std.testing.expectEqualStrings("holdout check regression", regressed.reason);
    try std.testing.expect(regressed.check_regression);
}

test "pairwise baseline mode computes gain and capped dimension eight" {
    const cases = [_]EvalCase{
        .{ .id = "dev-1", .check_count = 2 },
        .{ .id = "dev-2", .check_count = 2 },
    };

    const win_one = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_b, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 },
        .{ .test_id = "dev-2", .prefer = .label_b, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 },
    };
    const win_two = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 },
        .{ .test_id = "dev-2", .prefer = .label_a, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 },
    };
    const win_judges = [_]JudgeSubmission{
        .{ .orders = &.{ .baseline_as_a, .baseline_as_a }, .votes = &win_one },
        .{ .orders = &.{ .baseline_as_b, .baseline_as_b }, .votes = &win_two },
    };
    var useful = try PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .dev,
        .mode = .baseline,
        .cases = &cases,
        .judges = &win_judges,
    });
    defer useful.deinit(std.testing.allocator);
    try std.testing.expect(useful.verdict == null);
    try std.testing.expectEqualStrings("baseline comparison", useful.reason);
    try std.testing.expectEqual(PairwiseGain.useful, useful.gain);
    try std.testing.expectEqual(@as(?u8, 10), useful.dimension8);

    const loss_one = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 },
        .{ .test_id = "dev-2", .prefer = .label_a, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 },
    };
    const loss_two = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_b, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 },
        .{ .test_id = "dev-2", .prefer = .label_b, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 },
    };
    const loss_judges = [_]JudgeSubmission{
        .{ .orders = &.{ .baseline_as_a, .baseline_as_a }, .votes = &loss_one },
        .{ .orders = &.{ .baseline_as_b, .baseline_as_b }, .votes = &loss_two },
    };
    var harmful = try PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .dev,
        .mode = .baseline,
        .cases = &cases,
        .judges = &loss_judges,
    });
    defer harmful.deinit(std.testing.allocator);
    try std.testing.expectEqual(PairwiseGain.harmful, harmful.gain);
    try std.testing.expectEqual(@as(usize, 2), harmful.losses);
    // Candidate check counts are higher, but the harmful cap is 3.
    try std.testing.expectEqual(@as(?u8, 3), harmful.dimension8);
}

test "pairwise baseline dimension eight without checks follows win/loss counts" {
    const cases = [_]EvalCase{
        .{ .id = "dev-1" },
        .{ .id = "dev-2" },
    };
    const all_win_one = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_b, .margin = .clear },
        .{ .test_id = "dev-2", .prefer = .label_b, .margin = .clear },
    };
    const all_win_two = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear },
        .{ .test_id = "dev-2", .prefer = .label_a, .margin = .clear },
    };
    const win_judges = [_]JudgeSubmission{
        .{ .orders = &.{ .baseline_as_a, .baseline_as_a }, .votes = &all_win_one },
        .{ .orders = &.{ .baseline_as_b, .baseline_as_b }, .votes = &all_win_two },
    };
    var all_wins = try PairwiseGate.evaluate(std.testing.allocator, .{
        .mode = .baseline,
        .cases = &cases,
        .judges = &win_judges,
    });
    defer all_wins.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u8, 10), all_wins.dimension8);

    const mixed_one = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_b, .margin = .clear },
        .{ .test_id = "dev-2", .prefer = .label_a, .margin = .clear },
    };
    const mixed_two = [_]JudgeVote{
        .{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear },
        .{ .test_id = "dev-2", .prefer = .label_b, .margin = .clear },
    };
    const mixed_judges = [_]JudgeSubmission{
        .{ .orders = &.{ .baseline_as_a, .baseline_as_a }, .votes = &mixed_one },
        .{ .orders = &.{ .baseline_as_b, .baseline_as_b }, .votes = &mixed_two },
    };
    var mixed = try PairwiseGate.evaluate(std.testing.allocator, .{
        .mode = .baseline,
        .cases = &cases,
        .judges = &mixed_judges,
    });
    defer mixed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), mixed.wins);
    try std.testing.expectEqual(@as(usize, 1), mixed.losses);
    try std.testing.expectEqual(PairwiseGain.mixed, mixed.gain);
    try std.testing.expectEqual(@as(?u8, 5), mixed.dimension8);
}

test "pairwise gate rejects malformed cases and judge structures" {
    const one_case = [_]EvalCase{.{ .id = "t1", .check_count = 1 }};
    const votes = [_]JudgeVote{.{ .test_id = "t1", .prefer = .tie }};
    const judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &votes }};
    const no_judges: []const JudgeSubmission = &.{};

    try std.testing.expectError(error.NoCases, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &.{},
        .judges = &judges,
    }));
    const empty_id = [_]EvalCase{.{ .id = "" }};
    try std.testing.expectError(error.InvalidCaseId, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &empty_id,
        .judges = &judges,
    }));
    const duplicate = [_]EvalCase{
        .{ .id = "t1" },
        .{ .id = "t1" },
    };
    try std.testing.expectError(error.DuplicateCaseId, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &duplicate,
        .judges = &judges,
    }));
    try std.testing.expectError(error.MismatchedSplit, PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .holdout,
        .cases = &one_case,
        .judges = &judges,
    }));
    try std.testing.expectError(error.ModeSplitMismatch, PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .dev,
        .mode = .holdout,
        .cases = &one_case,
        .judges = &judges,
    }));
    const holdout_case = [_]EvalCase{.{ .id = "h1", .split = .holdout }};
    const holdout_vote = [_]JudgeVote{.{ .test_id = "h1", .prefer = .tie }};
    const holdout_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &holdout_vote }};
    try std.testing.expectError(error.ModeSplitMismatch, PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .holdout,
        .mode = .development,
        .cases = &holdout_case,
        .judges = &holdout_judges,
    }));
    try std.testing.expectError(error.ModeSplitMismatch, PairwiseGate.evaluate(std.testing.allocator, .{
        .split = .holdout,
        .mode = .baseline,
        .cases = &holdout_case,
        .judges = &holdout_judges,
    }));
    try std.testing.expectError(error.NoJudges, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &one_case,
        .judges = no_judges,
    }));
    const bad_order = [_]JudgeSubmission{.{ .orders = &.{}, .votes = &votes }};
    try std.testing.expectError(error.InvalidJudgeOrder, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &one_case,
        .judges = &bad_order,
    }));
}

test "pairwise gate rejects missing, duplicate and unknown ballots" {
    const cases = [_]EvalCase{.{ .id = "t1" }};
    const empty_votes = [_]JudgeVote{};
    const missing_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &empty_votes }};
    try std.testing.expectError(error.MissingBallot, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &missing_judges,
    }));

    const duplicate_votes = [_]JudgeVote{
        .{ .test_id = "t1", .prefer = .tie },
        .{ .test_id = "t1", .prefer = .tie },
    };
    const duplicate_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &duplicate_votes }};
    try std.testing.expectError(error.DuplicateBallot, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &duplicate_judges,
    }));

    const unknown_votes = [_]JudgeVote{.{ .test_id = "other", .prefer = .tie }};
    const unknown_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &unknown_votes }};
    try std.testing.expectError(error.UnknownTestId, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &unknown_judges,
    }));
}

test "pairwise gate rejects missing margins and invalid check counts" {
    const cases = [_]EvalCase{.{ .id = "t1", .check_count = 2 }};

    const no_margin_votes = [_]JudgeVote{.{ .test_id = "t1", .prefer = .label_a }};
    const no_margin_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &no_margin_votes }};
    try std.testing.expectError(error.MissingMargin, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &no_margin_judges,
    }));

    const missing_checks = [_]JudgeVote{.{ .test_id = "t1", .prefer = .tie }};
    const missing_checks_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &missing_checks }};
    try std.testing.expectError(error.InvalidCheckCount, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &missing_checks_judges,
    }));

    const too_high = [_]JudgeVote{.{ .test_id = "t1", .prefer = .tie, .a_checks_passed = 3, .b_checks_passed = 1 }};
    const too_high_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &too_high }};
    try std.testing.expectError(error.InvalidCheckCount, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &too_high_judges,
    }));

    const negative = [_]JudgeVote{.{ .test_id = "t1", .prefer = .tie, .a_checks_passed = -1, .b_checks_passed = 1 }};
    const negative_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &negative }};
    try std.testing.expectError(error.InvalidCheckCount, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &negative_judges,
    }));

    const nan_checks = [_]JudgeVote{.{ .test_id = "t1", .prefer = .tie, .a_checks_passed = std.math.nan(f64), .b_checks_passed = 1 }};
    const nan_judges = [_]JudgeSubmission{.{ .orders = &.{.baseline_as_a}, .votes = &nan_checks }};
    try std.testing.expectError(error.InvalidCheckCount, PairwiseGate.evaluate(std.testing.allocator, .{
        .cases = &cases,
        .judges = &nan_judges,
    }));
}

test "pairing key path guard rejects keys inside the blind output directory" {
    try std.testing.expect(try keyPathInsideOutput(std.testing.allocator, "/tmp/blind", "/tmp/blind/key.json"));
    try std.testing.expect(try keyPathInsideOutput(std.testing.allocator, "/tmp/blind", "/tmp/blind"));
    try std.testing.expect(try keyPathInsideOutput(std.testing.allocator, "/tmp/blind", "/tmp/blind/out/../key.json"));
    try std.testing.expect(!try keyPathInsideOutput(std.testing.allocator, "/tmp/blind", "/tmp/blind/../key.json"));
    try std.testing.expect(!try keyPathInsideOutput(std.testing.allocator, "/tmp/blind", "/tmp/blind2/key.json"));
    try std.testing.expect(!try keyPathInsideOutput(std.testing.allocator, "/tmp/blind", "/tmp/keys/key.json"));
    try std.testing.expect(!try keyPathInsideOutput(std.testing.allocator, "/tmp/blind/out", "/tmp/blind/key.json"));
    try std.testing.expect(try keyPathInsideOutput(std.testing.allocator, "blind", "blind/key.json"));
    try std.testing.expect(!try keyPathInsideOutput(std.testing.allocator, "blind", "other/key.json"));
    try std.testing.expect(try keyPathInsideOutput(std.testing.allocator, "/", "/key.json"));
}
