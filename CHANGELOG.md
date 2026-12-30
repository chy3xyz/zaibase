# Changelog

All notable changes to zaibase are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/) once it reaches 1.0.

## [Unreleased]

## [0.5.0] - 2026-12-30

### Added

- MIT license, contribution/security guidelines and this changelog.
- End-to-end integration test suite under `tests/` (loopback HTTP + SSE and
  retry, MCP stdio subprocess, workflow file-checkpoint resume) wired into
  `zig build test`.
- `zig build bench`: ReleaseSmall benchmark report and binary-size gate.
- `agentkit.AgentToolExecutor` + `ToolPolicy`: bridges a `ToolRegistry` +
  `ToolRunner` into an `agentkit.ToolExecutor` for `AgentRuntime` (JSON
  arguments converted to `ValidationField`s, schema/authority enforcement,
  allow/deny/approval policy); `examples/agent_runtime_demo.zig` now uses it.
- File-backed `memory.FileMemoryStore` (JSONL persistence for `MemoryStore`,
  atomic rewrite, capacity eviction, `error.InvalidEntry` /
  `MemoryStore.StoreError.StorageFailure`).
- `agentkit.ContextCompaction` (opt-in): truncates oversized tool results in
  the model-visible history (protected tools exempt, full result kept in
  `tool_invocations`) and drops the oldest non-system messages when the
  context window reaches its threshold while keeping system + recent messages;
  `AgentRunResult.compactions` reports applied actions.
- `agentkit.ToolExposure` (opt-in progressive tool exposure): only direct
  tools plus a synthetic `tool_search` meta-tool are sent to the provider;
  deferred schemas are activated on demand (`search` / `list` / `get_schema`)
  and added to the next request, and `tool_search` is removed once every
  deferred tool is active.
- `Swarm.token_budget` / `TokenBudget`: thread-safe shared budget exposed on
  `SwarmContext.budget` with `chargeTokens` / `budgetExhausted`; `RuntimeAgent`
  charges provider usage automatically; sequential, fan_out/vote and debate
  stop scheduling further work when exhausted (`SwarmRunResult.budget_exhausted`
  and `tokens_used`, `swarm.budget_exhausted` event); `Swarm.runWithBudget` and
  nested `SwarmTeam` share the parent run's budget.
- `Swarm.max_shared_output_bytes`: caps the `previous_output` view passed to
  the next agent/round in sequential/debate chains (UTF-8 safe tail with an
  omission marker) while recorded outputs stay complete.
- `evolution.Ledger` / `ImprovementLedger` (durable RSI ledger): append-only
  JSONL records (`run.started`, `proposal.evaluated`, `run.completed`,
  `run.paused`), `loadAll`, reconcile-only `recover` that marks unfinished runs
  paused without re-running them, and `SelfImprovementLoop.ledger` /
  `run_id` / `ts_unix_ms` integration with best-effort writes counted in
  `ImprovementReport.ledger_dropped`.
- `evolution.TwoStageGate` / `PromotionPolicy` / `outcomeFromGate`: deterministic
  JiuwenSwarm-style `continuous_two_stage_v2` promotion gate over frozen
  baselines and candidate scores (target gain threshold, independent full
  evaluation, non-target regression budget, strictly increasing mean, evidence
  check and policy version); `HistoricalRateEvaluator.min_samples` and
  `EvaluationOutcome.sample_count` add minimum-evidence gating.
- `evolution.ChangeRegistry` / `ChangeInput` / `ChangeVersion` /
  `RollbackGuard`: content-addressed (SHA-256 of `target + change`) immutable
  change versions persisted atomically, active-pointer switching with
  hash verification, old-pointer restoration on write failure, and rollback
  refused while improvement runs are active.
- Architecture references for every remaining top-level module: `core.md`,
  `contracts.md`, `config.md`, `effects.md`, `observability.md`,
  `runtime.md`, `app.md` and `servicekit.md`.
- Expanded unit tests for memory (`EpisodicMemory` eviction/filtering/clear,
  `FileMemoryStore` nested directories and malformed field rejection),
  contracts (envelope validity/meta defaults, empty capability manifest) and
  servicekit (reverse-order stop, start-failure short-circuit, health
  aggregation).

### Changed

- CI and Release workflows now install Zig 0.17.1 through the local
  `.github/actions/setup-zig` composite action, which downloads the official
  tarball for the runner platform and verifies its SHA-256 (replacing
  `mlugg/setup-zig@v1`, which could not resolve 0.17.x archives).
- Release workflow on `v*` tags validates that the tag, `build.zig.zon` and
  `PACKAGE_VERSION` agree, reruns format/build/test/bench and creates a GitHub
  Release with generated notes and automatic source archives.
- Test counts updated: 401 unit tests + 4 integration tests.

### Removed

- Placeholder `zaibase` executable (`src/main.zig`), its `zig build run` step
  and ReleaseSmall binary packaging from the release workflow; zaibase is a
  library and releases ship source archives.

### Fixed

- `effects.HttpClient.sendStream`: the native sink writer is now unbuffered,
  so small SSE events reach `StreamSink` as each network chunk arrives instead
  of being delayed until the stream ends (covered by a loopback SSE
  integration test).

## [0.4.0] - 2026-12-26

### Added

- Swarm concurrency and teams: `Swarm.max_concurrency` bounded worker pool,
  hierarchical `SwarmTeam` (nested swarms as agents), `include_previous`
  context forwarding, failure/cancellation propagation.
- Swarm cancellation and resume: `CancelToken`, `Swarm.cancel()`,
  `SwarmSnapshot` JSON round-trips, `Swarm.runResuming` for sequential,
  fan_out/vote and debate.
- Streaming, retries and multi-provider support: incremental SSE in
  `effects.HttpClient.sendStream`, `HttpProvider` streaming + exponential
  backoff, `AnthropicProvider`.
- RAG substrate (`agentkit.rag`): hashing/HTTP embeddings, in-memory vector
  store with JSON snapshots, chunker and `RagPipeline`.
- Workflow persistence: `MemoryCheckpointStore` / `FileCheckpointStore`,
  definition fingerprints and resume from stored step index.
- Runtime tool context helper `RuntimeAgent.MessageBuilder.build_with_context`.
- A source tree with 348 unit tests, 16 examples and 6 architecture docs.

## [0.3.0] - 2026-05-28

### Added

- Initial public release: zero-dependency Zig 0.17 framework with native
  logging (6 sinks, redaction), memory store, experience recording /
  simple learner, service kit, MCP client/server, workflow runner, agent
  providers and swarm coordination.
