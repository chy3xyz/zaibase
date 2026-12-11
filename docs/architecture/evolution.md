# Evolution Module

Self-evolution subsystem — records agent experiences, extracts insights from them
and closes the loop with a bounded, evaluation-gated improvement cycle.

## Module Layout

```
src/evolution/
├── root.zig        # Module exports
├── experience.zig  # Experience, ExperienceOutcome, NativeExperienceStore
├── learner.zig     # Insight, SimpleLearner, Learner vtable
└── improvement.zig # SelfImprovementLoop (RSI)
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
    .{ .max_rounds = 3, .min_score = 0.5, .target_accepted = 1 },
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

### Built-in evaluator

`HistoricalRateEvaluator` judges a proposal by the historical success rate of
the action it targets. "continue using" is accepted when the action performs
well, "review or replace" when it performs badly — the evaluator verifies that
the evidence still supports the suggestion.

```zig
var evaluator = HistoricalRateEvaluator.init(&store);
var loop = SelfImprovementLoop.init(allocator, learner.asLearner(), evaluator.asEvaluator(), .{});
```

### Safety properties

The loop is deliberately unable to change the system on its own:

1. **Bounded** — `max_rounds` and `max_proposals_per_round` cap the work.
2. **Gated** — a proposal is only accepted when the injected evaluator returns
   `accepted = true` *and* a score of at least `min_score`.
3. **Data, not code** — the framework never rewrites code or configuration.
4. **Explicit application** — the product applies an accepted proposal through
   the optional `on_accepted` callback; the framework only reports it.
5. **Observable** — every round and the final result are published on the
   runtime event bus (`evolution.improvement.round`,
   `evolution.improvement.completed`).

Runnable example: `examples/improvement_demo.zig`.
