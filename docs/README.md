# docs

## Quick Start

```bash
zig build                  # compile
zig build test             # run unit, integration and robustness tests (src/, tests/)
zig build bench            # ReleaseSmall benchmark + binary-size gate
zig-out/bin/logging-basic  # run a logging example
```

Add zaibase as a Zig dependency in `build.zig.zon`:

```zig
.dependencies = .{
    .zaibase = .{
        .url = "https://github.com/chy3xyz/zaibase/archive/<commit>.tar.gz",
        .hash = "...",
    },
},
```

Then in your code:

```zig
const zaibase = @import("zaibase");

var sink = zaibase.ConsoleSink.init(.trace, .pretty);
var logger = zaibase.Logger.init(sink.asLogSink(), .info);
logger.info("hello zaibase", &.{});
```

## Modules

| Document | Covers |
|----------|--------|
| `architecture/logging.md` | LogLevel, LogRecord, LogField, logger API, redaction, all sink types, observability integration |
| `architecture/core.md` | Domain/code constants, AppError mapping, ValidationValue/Rule/Validator/Report, path/env/injection/url security helpers |
| `architecture/contracts.md` | Envelope(T), EnvelopeMeta, TaskAccepted, CapabilityManifest |
| `architecture/memory.md` | MemoryStore vtable, MemoryEntry, MemoryQuery, EpisodicMemory, FileMemoryStore |
| `architecture/evolution.md` | Experience, ExperienceOutcome, NativeExperienceStore, SimpleLearner, Insight, self-improvement loop, durable ledger/recovery, two-stage promotion gate, content-addressed change versions/rollback |
| `architecture/agentkit.md` | Provider interface, streaming/retries, agent execution loop, context compaction, progressive tool exposure, tool executor bridge & policy, swarm coordination (token budget, shared output cap, cancellation, snapshots/resume, concurrency caps, nested teams), RAG |
| `architecture/tooling.md` | Tool registry, tool runner, script host, MCP client/server |
| `architecture/workflow.md` | Workflow steps, failure isolation, checkpoint persistence and resume |
| `architecture/config.md` | ConfigStore/ConfigChangeLog vtables, defaults/loader/parser, write pipeline, diff/redaction, side effects, hooks |
| `architecture/effects.md` | Effect contexts, EffectsRuntime, FileSystem, ProcessRunner, EnvProvider, Clock, HttpClient/streaming |
| `architecture/observability.md` | Observer vtables, Memory/Multi/Log/JsonlFile observers, metrics snapshot, trace scope and request/step/method/summary traces |
| `architecture/runtime.md` | AppContext assembly, EventBus/MemoryEventBus, TaskRunner, stream event/sink/body helpers, capability manifest JSON |
| `architecture/app.md` | Authority/RequestSource, CommandDefinition/Registry/Context, CommandDispatcher sync/async dispatch |
| `architecture/servicekit.md` | Service vtable, NativeEchoService, health reports, ServiceManager lifecycle and aggregation |

## Project

- Source: `src/`
- Examples: `examples/`
- Integration tests & benchmarks: `tests/`
- Conventions: `references/RULES.md`
- Contributing: `CONTRIBUTING.md` · Security: `SECURITY.md` · Changelog: `CHANGELOG.md`
- License: MIT (`LICENSE`)
