# zaibase

zaibase — Zig AI development base code. Provides shared foundational capabilities for `ourclaw` and other Zig applications.

> **Prerequisite:** use Zig 0.17.1 for build and tests.

## What's Included

| Module | Area | Status |
|--------|------|--------|
| `src/core/logging/` | Structured logging (zero external deps) | ✅ Production-ready |
| `src/memory/` | Agent episodic memory store | ✅ Active |
| `src/evolution/` | Self-evolution — experience recording, learner, RSI loop | ✅ Active |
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
| `src/agentkit/` | Providers, agent loop, swarm coordination, RAG | ✅ Active |

## Recent Changes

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
- **`src/evolution/`** — `Experience` recording, `NativeExperienceStore`, `SimpleLearner` that extracts success-rate insights from past actions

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
  `HistoricalRateEvaluator` scores proposals from past performance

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

## Documentation

- [Logging Reference](docs/architecture/logging.md) — logger API, redaction, sinks
- [Memory Reference](docs/architecture/memory.md)
- [Evolution Reference](docs/architecture/evolution.md) — experiences, learner, RSI loop
- [Agent Kit Reference](docs/architecture/agentkit.md) — providers, streaming/retries, agent loop, swarm, RAG
- [Tooling Reference](docs/architecture/tooling.md) — tools, runner, MCP, transports
- [Workflow Reference](docs/architecture/workflow.md) — steps, failure isolation, checkpoint resume
- [docs/README.md](docs/README.md) — Full document index
- `examples/` — Runnable demo programs

## Build & Test

```bash
zig build          # compile the framework and every example
zig build test     # run all tests
zig build fmt      # check formatting of src/ and examples/
```

All 348 unit tests pass on Zig 0.17.1 (macOS and Linux).

## Project Structure

```
src/
├── core/          # Core types: logging, validation, error, security
├── memory/        # Agent memory store (MemoryStore vtable + EpisodicMemory)
├── evolution/     # Self-evolution (Experience + Learner/Insight)
├── servicekit/    # Service vtable interface + ServiceManager
├── config/        # Configuration store & write pipeline
├── effects/       # Side-effect abstractions: file I/O, process, clock, HTTP
├── observability/ # Log observers, metrics, traces, request/step/summary traces
├── runtime/       # AppContext DI container, event bus, task runner
├── app/           # Command dispatch, CLI adapters
├── contracts/     # Shared envelopes, capability manifests
├── tooling/       # MCP client/server, script host, tool registry & runner
├── workflow/      # Workflow steps, failure isolation, checkpoint resume
├── agentkit/      # Providers, agent runtime, swarm, RAG
└── root.zig       # Public module exports
```
