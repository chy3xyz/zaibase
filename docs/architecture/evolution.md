# Evolution Module

Self-evolution subsystem — records agent experiences, extracts insights from them
and closes the loop with a bounded, evaluation-gated improvement cycle. The
improvement side also ships a durable JSONL ledger, a deterministic two-stage
promotion gate and a content-addressed change registry with guarded rollback.

## Module Layout

```
src/evolution/
├── root.zig        # Module exports
├── experience.zig  # Experience, ExperienceOutcome, NativeExperienceStore
├── learner.zig     # Insight, SimpleLearner, Learner vtable
├── improvement.zig # SelfImprovementLoop (RSI), HistoricalRateEvaluator
├── gate.zig        # TwoStageGate / PromotionPolicy (deterministic promotion gate)
├── pairwise.zig    # EvalCase/EvalSplit, PairwiseGate tally, PairingPlan blind order
├── fs_adapter.zig  # FileTreeSnapshot capture/restore, BlindMaterialAdapter
├── ledger.zig      # Ledger: append-only JSONL improvement journal + recovery
└── versioning.zig  # ChangeRegistry: content-addressed versions + rollback
```

## API Reference

### Experience

Records a single agent action and its result.

```zig
const exp = zaibase.evolution.Experience{
    .id = "exp_01",
    .action = "tool.execute",         // What was done
    .context_json = "{\"tool\":\"repo.health\"}",  // Structured context
    .outcome = .success,              // success | failure | partial
    .reward = 0.95,                   // Numeric feedback (0.0-1.0)
    .detail = "completed in 1.2s",    // Optional result detail
    .ts_unix_ms = 1000,
    .tags = &.{"tool"},
};
```

### ExperienceOutcome

```zig
pub const ExperienceOutcome = enum {
    success,   // Positive result
    failure,   // Negative result
    partial,   // Partial or degraded result
};
```

### NativeExperienceStore

Ring-buffer experience log. Drops oldest when full.

```zig
var store = zaibase.evolution.NativeExperienceStore.init(allocator, 1024);
defer store.deinit();
try store.record(exp);
const recent = try store.recent(allocator, 10);
```

### Insight

A structured pattern derived from past experiences.

```zig
pub const Insight = struct {
    title: []const u8,        // e.g. "tool.execute success rate"
    action: []const u8,       // the action the insight was derived from
    sample_count: usize,      // How many experiences
    success_rate: f64,        // 0.0 - 1.0
    suggestion: []const u8,   // "continue using" | "review or replace" | "monitor"
};
```

### SimpleLearner

Produces insights by grouping experiences by action and computing success rates.
The allocator is injected, so the caller owns the returned insights.

```zig
var learner = zaibase.evolution.SimpleLearner.init(allocator, &store);
const insights = try learner.insights(allocator, 10);  // Analyze last 10 experiences
defer {
    for (insights) |*insight| insight.deinit(allocator);
    allocator.free(insights);
}

// The erased interface used by the improvement loop:
const erased = learner.asLearner();
```

### Learner VTable

```zig
pub const Learner = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    pub const VTable = struct {
        insights: *const fn (ptr, allocator, limit) anyerror![]Insight,
    };
};
```

### Recording agent runs

`agentkit.ExperienceRecorder` bridges agent runs into this store: it turns
each `AgentRunResult` (and optionally each tool invocation) into an
`Experience` entry. Recording is observer-style — store failures are
swallowed and counted, never propagated. See
`docs/architecture/agentkit.md` for details.

## Self-Improvement Loop (RSI)

The loop closes the circle between experience and changed behaviour:

```
experiences → insights → improvement proposals → evaluation → ledger
```

```zig
var loop = zaibase.evolution.SelfImprovementLoop.init(
    allocator,
    learner.asLearner(),
    .{ .ptr = @ptrCast(&evaluator), .vtable = &.{ .evaluate = MyEvaluator.evaluate } },
    .{ .max_rounds = 3, .min_score = 0.5, .target_accepted = 1, .policy_version = "rate_v1" },
);

var report = try loop.run();
defer report.deinit(allocator);

for (report.proposals) |record| {
    // record.status: accepted | rejected | deferred
    // record.proposal.change, record.score, record.reason
}
```

### ImprovementProposal

A proposed change — plain data, never code.

```zig
pub const ImprovementProposal = struct {
    id: []const u8,       // e.g. "r0-i2"
    source: []const u8,   // the insight it came from
    change: []const u8,   // what should change
    target: []const u8,   // what it targets (tool id, policy name, ...)
    metric: []const u8,   // metric it is expected to improve
};
```

### EvaluationOutcome

```zig
pub const EvaluationOutcome = struct {
    accepted: bool = false,
    score: f64 = 0.0,
    reason: []const u8 = "",
    sample_count: usize = 0, // evidence samples inspected (0 = unreported)
};
```

### Built-in evaluator

`HistoricalRateEvaluator` judges a proposal by the historical success rate of
the action it targets. "continue using" is accepted when the action performs
well, "review or replace" when it performs badly — the evaluator verifies that
the evidence still supports the suggestion. `min_samples` (default 1) requires
a minimum number of matching experiences before any verdict; the reported
`sample_count` is the number of matching samples inspected and
`min_samples = 0` behaves like the original no-threshold check.

```zig
var evaluator = zaibase.evolution.HistoricalRateEvaluator.init(&store);
evaluator.min_samples = 3;
var loop = SelfImprovementLoop.init(allocator, learner.asLearner(), evaluator.asEvaluator(), .{});
```

### Durable improvement ledger & recovery

`evolution.Ledger` (also exported as `ImprovementLedger`) appends one JSON
object per line to a file: `run.started`, `proposal.evaluated`,
`run.completed` and `run.paused`. Attach it to the loop and give the run an
id/timestamp:

```zig
var journal = zaibase.evolution.Ledger.init(allocator, io, ".zaibase/improvement.jsonl");
var loop = SelfImprovementLoop.init(allocator, learner.asLearner(), evaluator.asEvaluator(), .{});
loop.ledger = &journal;
loop.run_id = "run-2026-12-29";
loop.ts_unix_ms = 1767000000000;

var report = try loop.run();
defer report.deinit(allocator);
// report.ledger_dropped counts best-effort ledger appends that failed.
```

Ledger writes from the loop are observer-style: a storage failure never aborts
an improvement run, it only increments `ImprovementReport.ledger_dropped`.
Direct `Ledger.append` returns `error{StorageFailure, InvalidEntry}` (plus
`OutOfMemory`) for callers that want strict handling. `append` performs a
stateless positional write at the current end of file without locking, so
callers must serialize concurrent writers (use one ledger per writer or a
shared single-writer owner).

`Ledger.loadAll(allocator)` reloads all entries in order (a missing file yields
an empty slice; malformed lines return `error.InvalidEntry`; files over the
16 MiB limit return `error.StorageFailure`).
`Ledger.recover(allocator, options)` scans the journal and appends one
`run.paused` marker (default reason `"interrupted"`) for every run that has a
`run.started` entry but no terminal `run.completed` / `run.paused` entry:

```zig
var report = try journal.recover(allocator, .{ .reason = "restart" });
defer report.deinit(allocator);
// report.scanned_runs, report.paused_runs[i].{run_id, proposals, rounds, ...}
```

Recovery is reconcile-only: it never re-runs a learner or evaluator, and
calling it again is idempotent because the paused marker makes the run terminal.
If a storage failure interrupts recovery after some markers were appended, those
markers remain; the next `recover` call completes the remaining runs without
duplicating markers.

### Two-stage promotion gate

`evolution.TwoStageGate` implements the deterministic rules of JiuwenSwarm's
RSI `continuous_two_stage_v2` policy. Callers supply frozen-baseline and
candidate scores; no model calls or I/O happen in the gate.

```zig
const gate = zaibase.evolution.TwoStageGate.init(.{
    .min_improvement = 0.05,           // default (must be exceeded per target)
    .non_target_max_regression = 0.05, // default per non-target case
    .min_evidence = 1,                 // optional evidence threshold
});
const decision = gate.evaluate(.{
    .target_cases = &.{.{ .baseline = 0.5, .candidate = 0.75 }},
    .full_target_cases = &.{.{ .baseline = 0.5, .candidate = 0.75 }},
    .full_non_target_cases = &.{.{ .baseline = 0.75, .candidate = 0.703125 }},
    .evidence_count = 2,
    .evidence_passed = true,
});
// decision.accepted, decision.stage (.target_gate / .full_evaluation /
// .evidence / .passed), decision.reason, decision.score, decision.baseline_score,
// decision.mean_delta, decision.worst_target_delta,
// decision.worst_non_target_regression, decision.policy_version
```

The stages, in order:

1. **Target gate** — `target_cases` must be non-empty, every score finite, and
   every candidate - baseline delta must be strictly greater than
   `min_improvement`.
2. **Independent full evaluation** — `full_target_cases` must be non-empty,
   every full target must still improve (`delta > 0`), every non-target
   regression (`baseline - candidate`) must be at most
   `non_target_max_regression`, and the mean candidate score across all full
   cases must be strictly greater than the mean baseline score.
3. **Evidence** — `evidence_passed` must be true and `evidence_count` must be
   at least `min_evidence`.

The gate returns static reason strings and the policy version so a custom
`ImprovementEvaluator` can delegate to it. `outcomeFromGate(decision)` converts
a `Decision` into an `EvaluationOutcome`, and `ImprovementConfig.policy_version`
records the policy in the ledger's `run.started` entry.

### Pairwise adjudication & blind pairing

`evolution.PairwiseGate` and `evolution.PairingPlan` provide the deterministic
protocol behind blind A/B evaluation. They are pure logic: no model calls, file
I/O, prompts or process spawning. The rules are adapted from
[darwin-skill](https://github.com/alchaincyf/darwin-skill)'s tally/pairing
protocol (MIT) but kept substrate-neutral: callers supply body sizes and a
`metadata_only_change` flag instead of `SKILL.md` or version-name assumptions.

`PairwiseGate.evaluate(allocator, input)` validates cases, presentation orders
and ballots (returning named `PairwiseError` values such as `MissingBallot`,
`DuplicateBallot`, `UnknownTestId`, `MissingMargin`, `InvalidCheckCount`,
`ModeSplitMismatch`), then returns a `PairwiseResult` owning per-case outcomes
(free with `deinit`). `split` and `mode` must agree: `.holdout` mode requires
`.holdout` cases, while `.baseline`/`.development` require `.dev` cases.

```zig
const cases = [_]zaibase.EvalCase{
    .{ .id = "dev-1", .check_count = 2 },
    .{ .id = "dev-2", .check_count = 2 },
};
const judge_one_votes = [_]zaibase.JudgeVote{
    .{ .test_id = "dev-1", .prefer = .label_b, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 },
    .{ .test_id = "dev-2", .prefer = .label_b, .margin = .clear, .a_checks_passed = 1, .b_checks_passed = 2 },
};
const judge_two_votes = [_]zaibase.JudgeVote{
    .{ .test_id = "dev-1", .prefer = .label_a, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 },
    .{ .test_id = "dev-2", .prefer = .label_a, .margin = .clear, .a_checks_passed = 2, .b_checks_passed = 1 },
};
const judges = [_]zaibase.JudgeSubmission{
    .{ .orders = &.{ .baseline_as_a, .baseline_as_a }, .votes = &judge_one_votes },
    .{ .orders = &.{ .baseline_as_b, .baseline_as_b }, .votes = &judge_two_votes },
};
var result = try zaibase.PairwiseGate.evaluate(allocator, .{
    .split = .dev,
    .mode = .development,
    .cases = &cases,
    .judges = &judges,
    .baseline_body_bytes = 100,
    .candidate_body_bytes = 96,
});
defer result.deinit(allocator);
```

Behavior:

- **Vote mapping** — `LabelOrder` maps visible labels A/B to the hidden baseline
  and candidate sides; `BallotChoice` is the judge's `label_a`, `label_b` or
  `tie` choice. `BallotMargin` is `clear` or `slight` (a tie ignores margin;
  `none` is rejected for a non-tie vote).
- **Majority and clear votes** — a case has a side majority when more than half
  of its votes pick that side; it becomes `win`/`loss` only when at least one
  vote for that side is `clear`, except the sweep rule below.
- **Sweep exception** — when more than one case exists and every cast vote
  across the round favors the same side, even `slight` votes count as a win for
  that side.
- **Checks** — when a case declares `check_count > 0`, every judge must supply
  both check counts in `0..check_count` (finite); per-case medians are computed
  for each side. Any case where the candidate median is lower than the baseline
  median sets `check_regression = true`.
- **Modes** — `.baseline` has no verdict and computes `gain` plus the capped
  `dimension8` score (0-10); `.development` returns `keep` / `revert` /
  `pending` (check regression forces `revert`; vote ties need more checks or a
  shorter candidate body; `metadata_only_change` is `pending` first);
  `.holdout` returns `accept` unless losses outnumber wins or a check regressed
  (`reject`).
- **Fact claims** — non-blank `fact_claim` strings are counted in
  `fact_claim_count` and set `needs_fact_verification`; they never change the
  verdict. The caller verifies them.

`PairingPlan.init(allocator, cases, judge_count, seed)` generates deterministic
blind presentation orders: judges 1, 3, 5... draw seeded per-case orders and
even judges mirror the previous judge's order per case
(`LabelOrder.reverse()`). `orderFor(judge_index, case_index)` returns the
mapping for one judge/case pair; free the plan with `deinit`. The plan is
secret key material: keep it out of judge-visible directories and do not expose
it to judges. `keyPathInsideOutput(allocator, out_dir, key_path)` is a pure
lexical guard returning true when the key path resolves to or inside the blind
output directory (dot/dot-dot components are resolved; symlink resolution and
case folding remain the caller's responsibility). Both paths must be in the same
lexical form, for example both absolute; relative paths are not resolved
against the current working directory.

### Filesystem snapshot/restore & blind material adapter

`evolution.FileTreeSnapshot` and `evolution.BlindMaterialAdapter` connect the
pairwise protocol to real files through `effects.FileSystem` (no direct
`std.fs` calls in the adapter, so callers can inject a fake backend). Both are
substrate-only: they copy, compare, redact and write files, but never invoke
models, prompts or processes.

#### FileTreeSnapshot

```zig
var snapshot = zaibase.FileTreeSnapshot.init(fs);
const captured = try snapshot.capture(allocator, source_root, snapshot_root, .{
    .exclude_names = &.{"transcript.md"},
    .exclude_prefixes = &.{"cache/private"},
});
const restored = try snapshot.restore(allocator, snapshot_root, target_root, .{
    .exclude_names = &.{"transcript.md"},
    .exclude_prefixes = &.{"cache/private"},
});
```

- **Capture** makes `snapshot_root` match the included part of `source_root`:
  new/changed files are written with `atomicWriteFile`, unchanged files are
  skipped (`files_unchanged`), extra snapshot files are deleted
  (`files_removed`), and missing/empty source directories are created. Reports
  include `files`, `directories`, `bytes`, `files_written`, `bytes_written`,
  `files_unchanged`, `files_removed` and `directories_created`.
- **Restore** writes snapshot files into `target_root` using
  `atomicWriteFile`, skips identical target files, creates missing directories
  and deletes extra target files. It performs the same preflight as capture:
  conflicts (`PathConflict` when a file would replace a directory or a
  directory would replace a file), limit violations and option errors are
  detected before any target file is written or deleted.
- **Exclusions** — `exclude_names` matches an entry basename at any depth and
  `exclude_prefixes` matches a relative path prefix (exact or ancestor
  directory). Exclusions apply on both source and destination traversal, so an
  excluded file in the destination is never copied over and never deleted.
- **Safety and limits** — `SnapshotOptions.max_entries` (files + directories),
  `max_depth` (root children have depth 1), `max_file_bytes` (inclusive) and
  `max_total_bytes` bound work; violations return named errors
  (`TooManyEntries`, `DepthLimitExceeded`, `FileTooLarge`,
  `TotalBytesExceeded`). Entry names that are empty, `.`, `..`, or contain
  `/`, `\` or NUL return `InvalidEntryName`; symlinks and other special entries
  return `UnsupportedEntry` (excluded entries are skipped before kind checks).
  Overlapping source/snapshot/target roots return `RootOverlap` using the same
  lexical path rules as `keyPathInsideOutput` (both paths in a checked pair
  must use the same lexical form, for example both absolute; symlink
  resolution and case folding stay the caller's responsibility); missing roots
  return `SourceMissing` or `SnapshotMissing`.
- **Limits of atomicity** — only single-file writes are atomic. Capture and
  restore are not whole-tree transactions, so a mid-operation filesystem error
  can leave a partially updated tree. `effects.FileSystem` has no directory
  deletion call, so extra destination directories are left in place and may
  remain empty after restore or overwrite. All `FileSystem` errors other than
  `OutOfMemory` are mapped to `StorageFailure`.

#### BlindMaterialAdapter

```zig
var plan = try zaibase.PairingPlan.init(allocator, &cases, judge_count, seed);
defer plan.deinit(allocator);

var adapter = zaibase.BlindMaterialAdapter.init(fs);
const report = try adapter.generate(allocator, .{
    .cases = &cases,
    .plan = &plan,
    .baseline_root = "runs/baseline",
    .candidate_root = "runs/candidate",
    .output_root = "runs/blind",
    .key_path = ".zaibase/blind-key.json",
    .redact_paths = &.{worktree_root},
    .overwrite = false,
});
```

- **Layout** — for each judge `n` (1-based) and case, the adapter writes
  `output_root/j<n>/<case-id>/A/<relative file>` and `.../B/<relative file>`.
  `plan.orderFor(judge_index, case_index)` maps baseline/candidate to labels A
  and B exactly like `PairwiseGate`; even judges mirror odd judges in reverse.
  Case trees are copied with `atomicWriteFile` and empty directories are
  recreated. `BlindMaterialReport` reports `judges`, `cases`, `files_copied`,
  `bytes_written` and `redacted_files`.
- **Key JSON** — written to `key_path` after the material tree with the shape
  `{"j1":{"case-1":{"A":"baseline","B":"candidate"}}}`. `key_path` is
  rejected with `KeyInsideOutput` when it resolves to/inside `output_root` and
  with `KeyConflict` when it overlaps `baseline_root`, `candidate_root` or
  contains `output_root`. Case ids must be safe single path components
  (`InvalidCaseId`); duplicate ids return `DuplicateCaseId`. Plans with no
  judges or mismatched case counts return `NoJudges` / `InvalidPlan`.
- **Exclusions and validation** — default `exclude_names` are `.git`,
  `__pycache__` and `transcript.md`; `exclude_prefixes` is also supported.
  Every baseline/candidate case directory must exist and contain at least one
  included file (`MissingCaseOutput`, `EmptyCaseOutput`). All roots and the
  key are validated before anything is created; baseline, candidate and output
  roots may not overlap (`RootOverlap`). Limits (`max_entries`, `max_depth`,
  `max_file_bytes`, `max_total_bytes` where the byte budget is shared across
  all copied input files) return the same named errors as snapshots.
- **Output handling** — a non-empty `output_root` fails with `OutputExists`
  unless `overwrite = true`. With overwrite, all existing files under
  `output_root` are deleted (directories cannot be deleted), planned files that
  collide with an existing directory return `PathConflict` during preflight
  before any deletion, and the full preflight (all case files read, output
  conflict checks, key serialization) completes before the first mutation or
  write.
- **Redaction** — copied file bytes have `baseline_root`, `candidate_root` and
  any `redact_paths` replaced by `redaction_marker` (default `<dir>`). Matching
  is longest-first and covers raw, JSON-string-escaped and percent-encoded
  (uppercase and lowercase hex) path forms; `redacted_files` counts copies whose bytes
  changed. File names are not redacted. Key writing happens after material
  writes and is not part of a whole-tree transaction.

### Content-addressed change versions & rollback

`evolution.ChangeRegistry` (also exported as `ChangeRegistry`) stores immutable
change versions identified by the SHA-256 of `target + 0x00 + change`
(`id = "v-" + first 16 hex chars`). The active pointer and all versions live in
one JSON document written atomically (temp file + rename).

```zig
var registry = try zaibase.evolution.ChangeRegistry.init(allocator, io, ".zaibase/changes.json");
defer registry.deinit();

const outcome = try registry.register(.{
    .target = "tool.search",
    .change = "use fewer results",
    .source = "insight-1",
    .created_at_unix_ms = 1767000000000,
});
try registry.activate(outcome.id, 1767000001000);

// Rollback is refused while improvement runs are active.
try registry.rollback(previous_id, .{ .active_runs = 0 }, 1767000002000);
```

- `register` is idempotent for identical target + change; a new version defaults
  its `parent_id` to the active version unless one is supplied. If two
  distinct payloads ever share the 16-hex id prefix, `register` returns
  `error.VersionCollision`.
- When switching to a different version, `activate` and `rollback` recompute
  the content hash and return `error.VersionCorrupted` if the stored payload no
  longer matches; `rollback` returns `error.ActiveRunConflict` when
  `guard.active_runs > 0`. Rolling back to the already-active version is a
  no-op that returns before the guard and hash checks (matching upstream).
  Unknown ids return `error.VersionNotFound`.
- If persisting the new active pointer fails, the in-memory active pointer is
  restored to the previous version and `error.StorageFailure` is returned.
- The registry only records version metadata, ids, hashes and provenance. It
  never rewrites prompts, tools, code or configs — applying a change stays in
  the product layer, e.g. from `SelfImprovementLoop.on_accepted`.

### Safety properties

The loop is deliberately unable to change the system on its own:

1. **Bounded** — `max_rounds` and `max_proposals_per_round` cap the work.
2. **Gated** — a proposal is only accepted when the injected evaluator returns
   `accepted = true` *and* a score of at least `min_score`; the two-stage gate
   makes the accepted evaluation deterministic and regression-aware.
3. **Data, not code** — the framework never rewrites code or configuration.
4. **Explicit application** — the product applies an accepted proposal through
   the optional `on_accepted` callback; the framework only reports it and, when
   used, versions the proposal in the registry.
5. **Observable** — every round and the final result are published on the
   runtime event bus (`evolution.improvement.round`,
   `evolution.improvement.completed`); the optional ledger keeps an append-only
   on-disk record and recovery only marks interrupted runs paused.

Runnable example: `examples/improvement_demo.zig`.

## Relation to JiuwenSwarm RSI

The ledger, two-stage gate and version registry borrow mechanisms (not code)
from [JiuwenSwarm](https://github.com/openJiuwen-ai/jiuwenswarm) RSI
(Apache-2.0). Upstream references:

- `jiuwenswarm/agents/harness/common/rsi/`: `task_store.py`, `recovery.py`,
  `event_journal.py`, `projector.py`, `worker.py`, `materializer.py`,
  `harness_activation.py` (persisted task lifecycle, event journal/projection,
  restart reconciliation, content-addressed harness versions and rollback).
- `docs/zh/Harness.md`: `continuous_two_stage_v2` promotion policy
  (two-stage score gate, per-target gain threshold, non-target regression
  budget, strictly increasing mean, evidence checks, retained policy).

Differences in zaibase:

- The ledger is a flat append-only JSONL journal without a task queue, worker,
  tree projection or UI push channel; recovery only appends `run.paused`
  markers and never re-enqueues or restarts work.
- The gate is a pure deterministic helper over caller-supplied scores; it does
  not run evaluations or call models.
- The registry keeps version metadata and content hashes only; it does not
  hot-load agent packages or broadcast activation to live agents.
- Upstream's actual search/optimizer engine lives in the separate `openjiuwen`
  dependency and was not inspected, so this module borrows the orchestration
  and evaluation rules visible in JiuwenSwarm, not the search algorithm.
