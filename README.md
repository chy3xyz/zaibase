# zaibase

[![CI](https://github.com/chy3xyz/zaibase/actions/workflows/ci.yml/badge.svg)](https://github.com/chy3xyz/zaibase/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17.1-orange.svg)](https://ziglang.org/)

zaibase — Zig AI development base code. Provides shared foundational capabilities for `ourclaw` and other Zig applications.

> **Prerequisite:** use Zig 0.17.1 for build and tests.

## Positioning

zaibase is a **zero-dependency Zig substrate library** (`build.zig.zon` has
`.dependencies = .{}`), not a ready-to-run agent binary. It supplies the
building blocks — logging, memory, tooling/MCP, workflows, agent providers,
agent runtime, swarm, RAG, evolution — and leaves prompt assembly, model
routing, channels, gateways, approval UX and deployment to the product layer.

Compared with standalone assistant runtimes (for example NullClaw, a single
binary with chat channels and a gateway, or KrillClaw, a tiny edge-focused
agent binary under BSL 1.1), zaibase is aimed at Zig projects that want
to embed these mechanics as a library on the standard library alone; a
single-binary assistant is a product that could be built on top of it. This
is a scope difference, not a claim that one replaces the other.

## What's Included

| Module | Area | Status |
|--------|------|--------|
| `src/core/logging/` | Structured logging (zero external deps) | ✅ Production-ready |
| `src/memory/` | Agent memory store (in-memory + JSONL file-backed) | ✅ Active |
| `src/evolution/` | Self-evolution — experience recording, learner, RSI loop, ledger/recovery, promotion gate, change versions, pairwise adjudication/blind pairing, file-tree snapshot & blind material adapter | ✅ Active |
| `src/servicekit/` | Service vtable interface + lifecycle manager | ✅ Active |
| `src/core/validation/` | Config & request validation | ✅ Active |
| `src/observability/` | Traces, metrics, observers | ✅ Active |
| `src/contracts/` | Shared error model, envelopes, capability manifests | ✅ Active |
| `src/config/` | Config store, write pipeline | ✅ Active |
| `src/runtime/` | AppContext, event bus, task runner | ✅ Active |
| `src/app/` | Command dispatch, CLI adapters | ✅ Active |
| `src/effects/` | File I/O, process runner, clock, HTTP client | ✅ Active |
| `src/tooling/` | MCP client/server, script host, tool registry | ✅ Active |
| `src/workflow/` | Workflow steps, failure isolation, checkpoint resume | ✅ Active |
| `src/agentkit/` | Providers, agent loop, context compaction, progressive tools, tool executor bridge, swarm coordination, RAG | ✅ Active |

## Recent Changes

### Pairwise Adjudication, Blind Pairing & Filesystem Adapters (Unreleased)

- **Deterministic pairwise gate** (`evolution.PairwiseGate`): pure-logic blind
  A/B tally over generic `EvalCase`/`EvalSplit` inputs with `JudgeVote`,
  `LabelOrder` presentation mapping and named `PairwiseError` validation
  errors; supports `clear`/`slight` votes, all-votes-same-side sweep, per-case
  check medians and regression detection, dev `keep`/`revert`/`pending`,
  holdout `accept`/`reject`, baseline `gain` + capped `dimension8`, and
  `fact_claim` surfacing as `needs_fact_verification`.
- **Deterministic blind pairing plan** (`evolution.PairingPlan`): seeded
  per-case A/B orders for odd judges and reversed mirrored orders for even
  judges; the plan stays pure data and callers own secret-key separation.
- **Filesystem snapshot/restore** (`evolution.FileTreeSnapshot`):
  `effects.FileSystem`-based capture/restore with exclusions on both sides,
  safe entry-name validation, root-overlap/path-conflict preflight,
  entry/depth/byte limits, single-file atomic writes, unchanged detection and
  stale-file removal; symlinks/other special entries are rejected and
  `FileSystem` failures map to named `SnapshotError`s.
- **Blind material generator** (`evolution.BlindMaterialAdapter`): writes
  `j<n>/<case>/A|B` trees from `PairingPlan` orders, a separate key JSON
  outside the output root, default `.git`/`__pycache__`/`transcript.md`
  exclusions, output-exists/overwrite/conflict guards and longest-first
  raw/escaped/percent-encoded path redaction before writing.
- **Tests**: 15 new unit tests cover pairing determinism/reversal, win/tie/
  shorter-body rules, slight-only sweep, check regression/fact claims, holdout
  modes and mode/split mismatch, baseline dimension-8 branches, malformed-input
  errors and the lexical key/output path guard; 11 more cover snapshot
  sync/restore, conflict and limit preflight, fake-filesystem rejection/error
  mapping, blind A/B/key/redaction/output handling. The suite now stands at
  **461 unit + 4 integration + 9 robustness tests**.

### Testing, Robustness & CI Hardening (Unreleased)

- **Denser module tests**: added unit tests across observability
  (multi/memory observer flush & fan-out, metrics counters/malformed
  payloads/vtable dispatch, log observer subsystem truncation, nested request
  trace scope restore, method/summary trace idempotency and levels, JSONL
  escaping), runtime (event bus limits/cursors/filters, stream event
  escaping, file sink, capability manifest escaping, task runner error
  transitions/async failures, AppContext file sinks), effects (missing env
  values, fake clock deadlines, filesystem vtable lifecycle, process runner
  limits/stdin), app (registry clone, dispatcher allowed sources/missing
  handlers/validation), workflow (missing task runner/event bus) and config
  (parser rejection/escapes, loader snapshot/env edge cases, store unchanged
  writes/escapes, pipeline preview/unconfigured/unchanged writes): the
  suite stood at 435 unit + 4 integration + 9 robustness tests before the
  pairwise additions above (now **450 unit**).
- **Robustness suite** (`tests/robustness.zig`, wired into `zig build test`):
  deterministic fixed-seed fuzzing for `WorkflowCheckpoint.fromJson`,
  `renderJsonEvent`, capability-manifest JSON and `ConfigValueParser`, plus
  concurrent stress tests for `MemoryObserver`, `MetricsObserver`,
  `MemoryEventBus`, `TaskRunner` async jobs and `TokenBudget`.
- **CI runner fix**: macOS matrix runner switched from `macos-latest`
  (macOS 26 Arm64, whose hosted capacity queue timed out after 15 minutes) to
  `macos-15-intel`, which also exercises the x86_64-macos toolchain download
  path (`aarch64-macos` is exercised locally).
- **Fixes found by the new tests**: `JsonlFileObserver` now writes at the
  tracked end offset instead of overwriting the file head and escapes topic
  control characters; `RequestTrace.begin` mixes a monotonic counter with
  wall-clock nanoseconds so nested requests get distinct trace ids; and
  `TaskRunner.markFailed` no longer double-frees the error code when a
  transition is rejected.
- **Windows evaluation**: `zig build -Dtarget=x86_64-windows-gnu` and
  `zig test --test-no-exec -target x86_64-windows-gnu src/root.zig` first fail
  at `src/effects/process_runner.zig` (`pollExited` uses POSIX
  `waitpid`/status decoding); later blockers were not evaluated because the
  build stops at that error. Windows is not yet a supported target and no
  Windows CI job was added.

### 0.5.0 Release Hardening, Module Docs & Tests

- **Pinned Zig toolchain in CI**: `.github/actions/setup-zig` downloads the
  official Zig 0.17.1 tarball for the runner platform and verifies its
  SHA-256 before putting `zig` on `PATH`; CI and Release no longer depend on
  `mlugg/setup-zig@v1`, which failed to resolve 0.17.x archives.
- **Cleaner release flow**: the placeholder `zaibase` executable
  (`src/main.zig`), its `zig build run` step and ReleaseSmall binary
  packaging were removed. Release tags must match `build.zig.zon` and
  `PACKAGE_VERSION`; the workflow reruns format/build/test/bench and creates
  a GitHub Release with generated notes and automatic source archives.
- **Complete architecture docs**: eight new references cover `core`,
  `contracts`, `config`, `effects`, `observability`, `runtime`, `app`
  and `servicekit`, so all 13 top-level modules have a reference document.
- **Denser tests**: added boundary tests for `EpisodicMemory` (eviction,
  filtering, duplicate/clear handling), `FileMemoryStore` (nested parent
  directories, clear persistence, malformed fields), `contracts` (envelope
  validity/meta defaults, empty manifest) and `servicekit` (reverse-order
  stop, start-failure short-circuit, health aggregation): 401 unit + 4
  integration tests at the 0.5.0 release.

### RSI Durability, Promotion Gate & Change Versions

- **Durable improvement ledger** (`evolution.Ledger` / `ImprovementLedger`):
  append-only JSONL journal for `run.started`, `proposal.evaluated`,
  `run.completed` and `run.paused`; `SelfImprovementLoop` writes to it on a
  best-effort basis (`ImprovementReport.ledger_dropped`), `loadAll` reloads
  history, and `recover` marks unfinished runs paused once without ever
  re-running them
- **Two-stage promotion gate** (`evolution.TwoStageGate`): deterministic
  `continuous_two_stage_v2`-style policy over frozen-baseline vs candidate
  scores — per-target gain above `min_improvement`, independent full
  evaluation with target-still-improved, non-target regression budget and
  strictly higher mean, plus an evidence threshold; `outcomeFromGate` bridges
  it to `EvaluationOutcome`, and `HistoricalRateEvaluator.min_samples` /
  `EvaluationOutcome.sample_count` add evidence sample gating
- **Content-addressed change versions** (`evolution.ChangeRegistry`): SHA-256
  (`target + change`) version ids, immutable records, atomic active-pointer
  persistence, hash verification before activate/rollback, active-run rollback
  guard, and old-pointer restoration when a pointer write fails

### Token-Saving Swarm & Context Controls

- **Context compaction** (`agentkit.ContextCompaction`, opt-in): truncates
  oversized tool results stored in the model-visible history (full result
  stays in `tool_invocations`; `protected_tools` exempt, UTF-8 safe) and trims
  the oldest non-system messages when the context window crosses its
  threshold, keeping system + recent messages; `AgentRunResult.compactions`
  reports how often it ran
- **Progressive tool exposure** (`agentkit.ToolExposure`, opt-in): the runtime
  exposes only `direct` tools plus a `tool_search` meta-tool; deferred tool
  schemas are activated on demand (`search` / `list` / `get_schema`) and added
  to the next request, and `tool_search` disappears once everything is active
- **Swarm token budget & shared output cap**: `Swarm.token_budget` creates a
  thread-safe `TokenBudget` shared through `SwarmContext`; `RuntimeAgent`
  reports provider usage automatically, the swarm stops scheduling further
  agents/rounds when exhausted (`SwarmRunResult.budget_exhausted`,
  `tokens_used`, `swarm.budget_exhausted` event), and
  `Swarm.max_shared_output_bytes` bounds the `previous_output` view handed to
  the next agent without altering recorded outputs; nested `SwarmTeam` runs
  share the parent budget via `Swarm.runWithBudget`

### Licensing, Integration Tests, Tool Bridge & File Memory

- **MIT license and community docs**: added `LICENSE` (MIT),
  `CONTRIBUTING.md`, `SECURITY.md` and `CHANGELOG.md`
- **End-to-end integration tests** (`tests/integration.zig`, wired into
  `zig build test`): real loopback HTTP retry (500 → 200) and incremental SSE
  delivery over a socket, an MCP stdio client talking to a real subprocess,
  and a workflow resuming from a `FileCheckpointStore` across runner
  instances
- **Benchmark + size gate**: `zig build bench` builds `tests/bench.zig` with
  ReleaseSmall, prints swarm/RAG/logging timings and fails if the binary
  exceeds 512 KiB (currently ~230 KiB)
- **Tool bridge** (`src/agentkit/tool_executor_bridge.zig`):
  `AgentToolExecutor` maps model tool calls onto `ToolRegistry` +
  `ToolRunner` (JSON arguments → schema-validated `ValidationField`s,
  authority enforcement), with a `ToolPolicy` allow/deny/approval gate;
  `examples/agent_runtime_demo.zig` now uses it
- **Persistent memory** (`src/memory/file_store.zig`): `FileMemoryStore`
  stores entries as JSONL, rewrites atomically on every mutation, trims to an
  optional capacity, and surfaces `StorageFailure` / `InvalidEntry`
- **Streaming fix**: `effects.HttpClient.sendStream` now forwards network
  chunks through an unbuffered sink writer, so small SSE events are delivered
  immediately instead of at end of stream
- **CI & release workflows**: CI runs format, build, tests and `zig build
  bench` on Ubuntu and macOS; a `v*` tag triggers a release job that verifies
  the tag, reruns the gates and creates a GitHub Release with generated notes
  (source archives are attached automatically by GitHub)

### Swarm Concurrency & Teams

- **Bounded parallel fan-out**: `Swarm.max_concurrency` caps the worker
  threads used by parallel `fan_out` / `vote` (`0` unbounded = one thread per
  runnable agent, `1` runs inline on the caller thread, `2..N` uses a
  pull-based worker pool); outputs and failures stay in registration order,
  skipped resumed roles never occupy a worker, and lifecycle events are still
  emitted in order from the main thread
- **Hierarchical teams**: new `agentkit.swarm_team.SwarmTeam` wraps a child
  `Swarm` as a `SwarmAgent` so a parent treats a sub-swarm as one participant;
  it returns the child consensus, can forward the parent `previous_output` as
  JSON `context_json`, propagates child failures and cancellation, and is
  exported from the package roots
- `examples/swarm_demo.zig` now demonstrates a bounded parallel fan-out and a
  nested review team

### Swarm Cancellation & Resume

- **Cooperative cancellation** (`src/agentkit/swarm.zig`): every run shares a
  thread-safe `CancelToken` through `SwarmContext.cancel`; agents poll
  `ctx.isCancelled()` and return `error.AgentCancelled`. `Swarm.cancel()`
  aborts the run with `error.SwarmCancelled` (even when `continue_on_error` is
  true), emits `swarm.cancelled` and releases parallel worker outputs; the
  token resets when the next run starts
- **Run snapshots & resume**: `SwarmSnapshot.fromResult` / `toJson` /
  `fromJson` (validated JSON, `SwarmSnapshotError`, round consistency checked);
  `Swarm.runResuming` validates task/strategy, reuses the completed prefix for
  `sequential` (re-running from the first failed/missing role onward) and
  completed roles for `fan_out` / `vote` without spawning skipped parallel
  workers, continues `debate` from `snapshot.rounds`, and emits
  `swarm.agent.skipped` plus a `resumed` flag on `swarm.started`
- `CancelToken`, `SwarmSnapshot`, `SwarmSnapshotError` and `AgentFailure` are
  exported from the package roots; `examples/swarm_demo.zig` demonstrates
  snapshot/resume and cancellation

### Swarm Hardening

- **Swarm substrate** (`src/agentkit/swarm.zig`): `fan_out` / `vote` support
  worker-thread parallel execution (`parallel = true`) with deterministic
  registration-order results and inline fallback; debate carries the previous
  output across rounds and stops early on consensus; vote ties resolve to the
  earliest output; outputs/failures record attempt counts and rounds
- **Blackboard ownership & safety**: copies keys and values, guards access with
  an atomic mutex (safe for parallel agents), adds `remove`
- **Observer-safe events**: event-bus failures set `degraded` / `dropped_events`
  instead of aborting a run; event payloads are now valid JSON objects (fixed
  double-quoted keys) including the failing error name
- **Exports & integration**: `ConcatenateAggregator` / `MajorityVoteAggregator`
  exported from package roots; `RuntimeAgent.MessageBuilder` gains
  `build_with_context` for chaining `previous_output` into prompts

### Streaming, Retries, Multi-Provider, RAG & Workflow Persistence

- **`src/agentkit/providers/http.zig`** — real SSE streaming (`completeStream`
  parses `data:` event lines and assembles tool-call deltas), retries HTTP
  429/5xx and transport failures with exponential backoff (`RetryConfig`), and
  escapes request JSON through `std.json`
- **`src/agentkit/providers/anthropic.zig`** — Anthropic Messages API provider
  (`POST /v1/messages`) with non-streaming and SSE streaming (text deltas and
  tool-input JSON deltas) over an injected `HttpClient`
- **`src/agentkit/rag/`** — RAG substrate: `EmbeddingProvider`
  (`HashingEmbeddingProvider` offline + `HttpEmbeddingProvider` OpenAI
  compatible), `VectorStore` / `InMemoryVectorStore`, chunker and `RagPipeline`
- **`src/workflow/checkpoint.zig`** — workflow persistence:
  `MemoryCheckpointStore` / `FileCheckpointStore`; the `WorkflowRunner`
  persists progress after each step and resumes from the stored step index
- **Incremental streaming transport**: `effects.HttpClient.sendStream` +
  `StreamSink` let `NativeHttpClient` forward response bytes as they arrive;
  both HTTP providers parse SSE incrementally and abort malformed/error streams
  (`StreamAborted`); buffered clients still work through a one-chunk fallback
- **Checkpoint definition fingerprint**: `WorkflowDefinition.fingerprint()` is
  stored in `WorkflowCheckpoint.definition_hash`; changed definitions (or
  legacy hash-0 checkpoints) never resume into stale progress
- **Vector store snapshots**: `InMemoryVectorStore.toJson` / `fromJson`
  persist the RAG index as validated JSON
- Named error sets narrow the provider/agent/workflow boundaries:
  `ProviderError`, `AgentRunError`, `WorkflowRunError`, `WorkflowSubmitError`
- Two new examples: `rag` and `workflow-persistence`; workflow module promoted
  to `evolving` and documented in `docs/architecture/workflow.md`

### Zero External Dependencies

- **Removed external `zig-logging`** — replaced with native 1,173-line logging module
- **Removed `zig-release`** — no longer required
- `build.zig.zon` has `.dependencies = .{}` — entire framework builds from Zig 0.17 stdlib only

### Zig 0.17.1 Adaptation

- `build.zig.zon` now requires `minimum_zig_version = "0.17.1"`; CI pins Zig 0.17.1
- All I/O uses `std.Io` APIs (Io.File, Io.Dir, Io.Timestamp)
- File sinks and effects require an `std.Io` parameter
- Every example in `examples/` is compiled by `zig build`, so a stale example can no
  longer rot unnoticed (6 of 10 examples were broken before this change)
- `src/tooling/mcp/` no longer sits unwired and uncompilable: it is exported through
  `zaibase.tooling.mcp` and covered by the test suite

### Built-in Log Redaction

- `Logger.initWithOptions` accepts a `redact_mode`
- `RedactMode` covers `none` / `full` / `partial_prefix` / `strict`
- `LogField.sensitiveString` marks a value as sensitive; `strict` additionally
  detects secret-looking keys such as `api_key` or `user.password`
- The in-memory sink now owns the payloads it retains, so redacted records stay
  valid after the logging call returns

### Agent Memory & Evolution

- **`src/memory/`** — `MemoryStore` vtable interface + `EpisodicMemory` ring-buffer implementation with tag/timestamp queries
- **`src/evolution/`** — `Experience` recording, `NativeExperienceStore`, `SimpleLearner` that extracts success-rate insights from past actions, plus the RSI improvement loop, durable ledger/recovery, two-stage promotion gate, content-addressed change registry and deterministic pairwise adjudication/blind pairing

### Swarm Coordination & Self-Improvement

- **`src/agentkit/swarm.zig`** — swarm substrate: role registry, owned + mutex
  blackboard, sequential / fan-out / debate / vote strategies (parallel
  `fan_out`/`vote`, debate early stop + cross-round context), deterministic
  aggregation, failure isolation + retry with attempt tracking, observer-safe
  JSON event-bus observability
- **`src/agentkit/runtime.zig`** — agent execution loop: provider → tool calls →
  provider, with iteration budget, fallback providers and callbacks
- **`src/agentkit/providers/`** — built-in `EchoProvider` (deterministic, offline)
  and `HttpProvider` (OpenAI-compatible chat completions)
- **`src/agentkit/experience_recorder.zig`** — records agent runs into the
  evolution experience store, closing the RSI loop (observer-style, errors
  swallowed)
- **`src/agentkit/runtime_agent.zig`** — adapter that lets an agent runtime act
  as a swarm agent; `build_with_context` exposes `previous_output` / `round` /
  role / blackboard so sequential and debate swarms can chain prompts
- **`src/evolution/improvement.zig`** — RSI loop: insights → improvement proposals →
  evaluation → ledger, bounded by rounds/proposals and gated by an evaluator;
  `HistoricalRateEvaluator` scores proposals from past performance and supports
  `min_samples` evidence gating
- **`src/evolution/ledger.zig`** — append-only JSONL ledger (`run.started`,
  `proposal.evaluated`, `run.completed`, `run.paused`) plus reconcile-only
  recovery that pauses interrupted runs without re-running them
- **`src/evolution/gate.zig`** — deterministic `TwoStageGate` promotion policy
  (frozen-baseline target gate, independent full evaluation with regression
  budget and strict mean improvement, evidence check)
- **`src/evolution/versioning.zig`** — `ChangeRegistry` content-addressed
  versions, active pointer, hash verification and guarded rollback
- **`src/evolution/pairwise.zig`** — deterministic `PairwiseGate` (blind A/B
  tally, dev/holdout verdicts, check-regression/win-tie rules, baseline gain
  and dimension-8 score) plus `PairingPlan` deterministic blind presentation
  orders; invalid ballots return named errors and fact claims surface as
  `needs_fact_verification`
- **`src/evolution/fs_adapter.zig`** — `FileTreeSnapshot` capture/restore and
  `BlindMaterialAdapter` generation over `effects.FileSystem`: exclusions,
  safe-name/path/limit preflight, atomic single-file replacement, separate key
  JSON and path redaction

All of it stays substrate-only: prompt assembly, model routing and applying a
change remain in the product layer.

### MCP Client & Server

- Server serves `tools/list` and dispatches `tools/call` to registered handlers
- Client builds requests and calls a server through the `McpTransport` vtable
- Three transports: `InProcess` (local), `Lines` (newline delimited JSON over any
  byte stream), `Stdio` (spawns an MCP server process); http is supplied by the
  product

### Service Kit

- **`src/servicekit/`** — `Service` vtable interface (start/stop/health), `NativeEchoService`, `ServiceManager` with lifecycle and aggregate health reporting

## Quick Start

```zig
const zaibase = @import("zaibase");

// Logger with console output
var sink = zaibase.ConsoleSink.init(.trace, .pretty);
var logger = zaibase.Logger.init(sink.asLogSink(), .info);

logger.info("hello zaibase", &.{});

// Scoped child logger
var child = logger.child("my_subsystem");
child.warn("something worth noting", &.{});

// With structured fields
logger.info("request completed", &.{
    zaibase.LogField.string("method", "GET"),
    zaibase.LogField.uint("duration_ms", 42),
});
```

### Use as a dependency

```zig
// build.zig.zon
.dependencies = .{
    .zaibase = .{
        .url = "https://github.com/chy3xyz/zaibase/archive/<commit>.tar.gz",
        .hash = "...",
    },
},
```

```zig
// build.zig
const zaibase = b.dependency("zaibase", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zaibase", zaibase.module("zaibase"));
```

Then import it in your code (`const zaibase = @import("zaibase");`). The
package has no external dependencies and builds from the Zig 0.17.1 standard
library alone.

### Agent loop with tools

```zig
var executor = zaibase.AgentToolExecutor.initPolicy(allocator, &runner, .{
    .allowed = &.{ "weather.get" },
    .denied = &.{"shell.exec"},
});
defer executor.deinit();

var runtime = zaibase.AgentRuntime.init(allocator, provider.provider(), .{});
runtime.setToolExecutor(executor.executor());
```

`examples/agent_runtime_demo.zig` runs this loop end to end offline (scripted
`EchoProvider` → `ToolRegistry`/`ToolRunner` → final answer).
`examples/swarm_demo.zig` demonstrates parallel fan-out, nested teams,
cancellation and snapshot resume; `examples/` holds all 16 runnable demos.

## Documentation

- [Logging Reference](docs/architecture/logging.md) — logger API, redaction, sinks
- [Memory Reference](docs/architecture/memory.md) — `EpisodicMemory`, `FileMemoryStore`
- [Evolution Reference](docs/architecture/evolution.md) — experiences, learner, RSI loop, durable ledger/recovery, two-stage gate, change versions/rollback
- [Agent Kit Reference](docs/architecture/agentkit.md) — providers, streaming/retries, agent loop, tool executor bridge, swarm, RAG
- [Tooling Reference](docs/architecture/tooling.md) — tools, runner, MCP, transports
- [Workflow Reference](docs/architecture/workflow.md) — steps, failure isolation, checkpoint resume
- [Core Reference](docs/architecture/core.md) — error model, validation, security helpers
- [Contracts Reference](docs/architecture/contracts.md) — envelopes, task acceptance, capability manifests
- [Config Reference](docs/architecture/config.md) — config store, defaults/loader, write pipeline
- [Effects Reference](docs/architecture/effects.md) — file system, process, env, clock, HTTP/streaming
- [Observability Reference](docs/architecture/observability.md) — observers, metrics, trace scope, request/step/method/summary traces
- [Runtime Reference](docs/architecture/runtime.md) — AppContext, event bus, task runner, stream helpers
- [App Reference](docs/architecture/app.md) — command types, registry, dispatcher
- [Service Kit Reference](docs/architecture/servicekit.md) — service vtable, health reports, ServiceManager
- [docs/README.md](docs/README.md) — Full document index
- `examples/` — Runnable demo programs
- [CONTRIBUTING.md](CONTRIBUTING.md) · [SECURITY.md](SECURITY.md) · [CHANGELOG.md](CHANGELOG.md)

## Build & Test

```bash
zig build          # compile the framework and every example
zig build test     # unit tests (src/) + integration & robustness tests (tests/)
zig build fmt      # check formatting of src/, examples/ and tests/
zig build bench    # ReleaseSmall benchmark report + 512 KiB binary-size gate
```

All 435 unit tests, 4 integration tests and 9 robustness/fuzz/stress tests pass
on Zig 0.17.1 (macOS arm64); CI is configured to run the same suite on
Ubuntu and macOS (`macos-15-intel`) using a pinned official Zig 0.17.1
tarball with SHA-256 verification. Integration tests live in `tests/integration.zig` (loopback
HTTP retry and incremental SSE, MCP stdio subprocess, file-checkpoint workflow
resume) with a small loopback helper in `tests/support/loopback.zig`;
`tests/robustness.zig` holds deterministic PRNG fuzzing and concurrency
stress tests; `tests/bench.zig` is the benchmark/size-gate program. Windows is
not yet a supported target (the `x86_64-windows-gnu` cross build currently
fails in the process runner's POSIX wait path). CI also runs `zig build
bench`, and the `Release` workflow verifies the tag against the package
version and publishes a GitHub Release with generated notes on `v*` tags (no
binary artifact is packaged; zaibase is a library).

## Project Structure

```
src/
├── core/          # Core types: logging, validation, error, security
├── memory/        # Agent memory store (MemoryStore vtable + EpisodicMemory + FileMemoryStore)
├── evolution/     # Self-evolution (Experience + Learner/Insight + ledger/gate/versioning)
├── servicekit/    # Service vtable interface + ServiceManager
├── config/        # Configuration store & write pipeline
├── effects/       # Side-effect abstractions: file I/O, process, clock, HTTP
├── observability/ # Log observers, metrics, traces, request/step/summary traces
├── runtime/       # AppContext DI container, event bus, task runner
├── app/           # Command dispatch, CLI adapters
├── contracts/     # Shared envelopes, capability manifests
├── tooling/       # MCP client/server, script host, tool registry & runner
├── workflow/      # Workflow steps, failure isolation, checkpoint resume
├── agentkit/      # Providers, agent runtime, tool executor bridge, swarm, RAG
└── root.zig       # Public module exports
tests/
├── integration.zig       # End-to-end tests (loopback HTTP/SSE, MCP stdio, workflow resume)
├── robustness.zig        # Deterministic fuzzing and concurrency stress tests
├── bench.zig             # ReleaseSmall benchmark + binary-size gate
└── support/loopback.zig  # Minimal loopback HTTP server helper
```

## License

MIT — see [LICENSE](LICENSE).
