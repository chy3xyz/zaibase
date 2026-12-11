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
| `src/workflow/` | Workflow steps & state machine | ⚠ Scaffold |
| `src/agentkit/` | Provider definitions, agent execution loop, swarm coordination | ✅ Active |

## Recent Changes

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

- **`src/agentkit/swarm.zig`** — swarm substrate: role registry, shared blackboard,
  sequential / fan-out / debate / vote strategies, pluggable result aggregation,
  failure isolation + retry, event-bus observability
- **`src/agentkit/runtime.zig`** — agent execution loop: provider → tool calls →
  provider, with iteration budget, fallback providers and callbacks
- **`src/agentkit/providers/`** — built-in `EchoProvider` (deterministic, offline)
  and `HttpProvider` (OpenAI-compatible chat completions)
- **`src/agentkit/experience_recorder.zig`** — records agent runs into the
  evolution experience store, closing the RSI loop (observer-style, errors
  swallowed)
- **`src/agentkit/runtime_agent.zig`** — adapter that lets an agent runtime act
  as a swarm agent (prompt assembly stays in the product)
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
- [Agent Kit Reference](docs/architecture/agentkit.md) — provider, agent loop, swarm
- [Tooling Reference](docs/architecture/tooling.md) — tools, runner, MCP, transports
- [docs/README.md](docs/README.md) — Full document index
- `examples/` — Runnable demo programs

## Build & Test

```bash
zig build          # compile the framework and every example
zig build test     # run all tests
zig build fmt      # check formatting of src/ and examples/
```

All 259 unit tests pass on Zig 0.17.1 (macOS and Linux).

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
├── workflow/      # Workflow steps & state machine
├── agentkit/      # Provider definitions
└── root.zig       # Public module exports
```
