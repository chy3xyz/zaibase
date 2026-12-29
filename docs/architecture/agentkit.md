# Agent Kit

Provider abstractions, the agent execution loop and the swarm coordination substrate.

The module provides **mechanics only**. Prompt assembly, model routing, channel
handling and session state stay in the product layer — see
`VNEXT_GROWTH_RULES.md`.

## Module Layout

```
src/agentkit/
├── root.zig             # Public API re-exports
├── provider_types.zig   # ProviderDefinition, health, model info
├── provider_registry.zig# Registry of known providers
├── llm_provider.zig     # LlmProvider vtable, Message, ToolCall, TokenUsage
├── providers/echo.zig   # EchoProvider: deterministic offline provider
├── providers/http.zig   # HttpProvider: OpenAI-compatible HTTP provider (SSE + retries)
├── providers/anthropic.zig # AnthropicProvider: Anthropic Messages API (SSE + retries)
├── rag/                 # RAG substrate: embeddings, vector store, chunker, pipeline
├── runtime.zig          # AgentRuntime: the execution loop
├── context_policy.zig   # ContextCompaction: tool result truncation + history trimming
├── tool_exposure.zig    # ToolExposure: direct tools + tool_search discovery
├── tool_executor_bridge.zig # AgentToolExecutor + ToolPolicy: ToolRegistry/ToolRunner → ToolExecutor
├── swarm.zig            # Swarm coordination substrate
├── swarm_team.zig       # SwarmTeam: a nested swarm acting as one agent
└── experience_recorder.zig # ExperienceRecorder: runs -> evolution store
```

## Provider Interface

```zig
pub const LlmProvider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        complete: *const fn (ptr: *anyopaque, request: CompletionRequest) ProviderError!CompletionResponse,
        completeStream: *const fn (ptr: *anyopaque, request: CompletionRequest, callback: StreamCallback) ProviderError!CompletionResponse,
        name: *const fn (ptr: *anyopaque) []const u8,
        deinit: *const fn (ptr: *anyopaque) void,
    };
};

/// Shared error set declared on the interface (RULES §4).
pub const ProviderError = error{
    ProviderDeinitialized,
    TransportError,
    HttpError,
    InvalidResponse,
    MissingChoice,
    ProviderFailure,
} || std.mem.Allocator.Error;
```

A `CompletionResponse` owns an arena; everything it returns is only valid until
`deinit()` is called.

Every provider maps failures onto the named `ProviderError` set; there is no
`anyerror!` on the provider boundary. `completeStream` forwards incremental
content through `StreamCallback.on_delta` and reports completion once with
`done = true`.

## Agent Runtime

The runtime drives one agent: it asks the provider for a completion, executes the
tool calls the provider asks for, feeds the results back and repeats until the
agent answers, the budget runs out or every provider fails.

```zig
var runtime = AgentRuntime.init(allocator, provider, .{
    .budget = .{ .max_iterations = 12 },
});
runtime.setToolExecutor(executor);
runtime.setFallback(.{ .providers = &.{ backup_provider } });

var result = try runtime.run(.{
    .model = "some-model",
    .messages = &.{.{ .role = .user, .content = "hello" }},
    .tools = &.{.{ .name = "repo.health", .description = "...", .parameters_schema = "{}" }},
});
defer result.deinit(allocator);
```

- The runtime never assembles prompts — messages come from the caller.
- Tool calls are dispatched through the injected `ToolExecutor`; the tool
  output is appended to the conversation as a `tool` message.
- `setFallback` registers providers that are tried, in order, when the primary
  provider fails.
- `IterationBudget` bounds the loop; `CallbackSurface` reports steps, tool
  progress, thinking and stream deltas. With `RuntimeConfig.stream = true`
  each iteration calls `provider.completeStream` and forwards deltas to
  `on_stream_delta`; providers without native streaming still work because
  `EchoProvider` emits its content as one delta.
- `ToolExecutor.execute` reports failures through the named `ToolExecutionError`
  set; the runtime turns any tool failure into `error.ToolExecutionFailed`.

### Context Window

`ContextWindow` tracks how much of the model context the conversation occupies.
Every iteration estimates the token size of the full history (roughly 4
characters per token) and compares it against `max_tokens`:

```zig
var runtime = AgentRuntime.init(allocator, provider, .{
    .context_window = .{ .max_tokens = 200_000, .compression_threshold = 0.8 },
    .callbacks = .{ .ctx = &state, .on_compress = onCompress },
});
```

Every iteration the runtime recomputes the estimate from the current history
(the value is overwritten, not accumulated) and compares it against
`max_tokens`. When the usage ratio reaches `compression_threshold`, the runtime
fires the `on_compress` callback (observer-style: the callback cannot mutate
the history). By default it does not compress on its own — prompt rewriting and
summarization stay in the product layer.

### Context Compaction (opt-in)

Long runs repeatedly send every tool result and old message to the provider.
`RuntimeConfig.compaction` enables deterministic, model-free compaction inspired
by long-session context offloading:

```zig
var runtime = AgentRuntime.init(allocator, provider, .{
    .context_window = .{ .max_tokens = 200_000, .compression_threshold = 0.8 },
    .compaction = .{
        .enabled = true,
        .max_tool_result_bytes = 4096,        // cap stored tool results (0 = unlimited)
        .protected_tools = &.{ "read_file", "read_pdf" },
        .keep_recent_messages = 6,
        .target_ratio = 0.5,
    },
});
```

- **Tool result truncation**: when a tool result exceeds `max_tool_result_bytes`,
the content stored in the model-visible `tool` message is cut on a UTF-8
boundary and suffixed with `truncation_marker` (default
`"\n...[truncated]"`). Names in `protected_tools` are never truncated. The
full result remains available in `AgentRunResult.tool_invocations`.
- **History trimming**: when the context window reaches
`compression_threshold`, `ContextCompaction.compactHistory` drops the oldest
non-system messages until the estimate falls to `max_tokens * target_ratio`
(or only `keep_recent_messages` non-system messages would remain). Leading
system messages and the newest messages are preserved; orphaned leading
`tool` messages left by the cut are removed so history stays valid.
- **Observability**: `AgentRunResult.compactions` counts truncations and trims;
`on_compress` still fires when the threshold is reached, after compaction has
updated `ContextWindow.used_tokens`.
- Compaction only provides mechanics — summarizing old turns with another model
or storing offloaded payloads externally remains a product-layer decision.

Result:

```zig
pub const AgentRunResult = struct {
    content: ?[]u8 = null,
    iterations: u32 = 0,
    usage: llm.TokenUsage = .{},
    stop_reason: AgentStopReason = .completed, // completed | budget_exhausted | provider_error | tool_failed
    tool_invocations: []AgentToolInvocation = &.{},
    compactions: u32 = 0,
};
```

### Progressive Tool Exposure (opt-in)

When a product registers many tools (for example an MCP registry), sending
every schema on every call dominates the prompt. `RuntimeConfig.tool_exposure`
keeps only an explicit *direct* set plus a synthetic `tool_search` meta-tool in
the provider's `tools` list; the remaining tools stay deferred and are
activated on demand for the next iteration:

```zig
var runtime = AgentRuntime.init(allocator, provider, .{
    .tool_exposure = .{
        .enabled = true,
        .direct = &.{ "repo.health", "file.read" },
        .max_results = 7,
        .search_tool_name = "tool_search", // reserved while exposure is active
    },
});
```

`tool_search` accepts a JSON object (empty arguments mean `list`):

| Arguments | Result |
|-----------|--------|
| `{"query":"weather"}` | Activates the best matching deferred tools (all whitespace-separated terms must match name or description; name hits rank above description hits; exact name matches get a bonus), up to `max_results`. |
| `{"operation":"list"}` | Lists deferred tool names with descriptions capped at 120 bytes (no schemas). |
| `{"operation":"get_schema","tool":"name"}` (or `{"tool":"name"}`) | Activates one exact tool. |
| `{"limit":N}` | Per-call cap clamped to `1..max_results`. |

- Activated tools are appended to the exposed slice for the next provider call;
their schemas borrow from the caller's `AgentRunRequest.tools`.
- When every deferred tool is active, `tool_search` is removed from the exposed
list so the model pays no extra schema for discovery.
- `tool_search` calls are intercepted by the runtime and never reach the
injected `ToolExecutor`; they are still recorded in
`AgentRunResult.tool_invocations`. Invalid arguments and unknown tools return
`{"error":"..."}` JSON so the model can recover instead of aborting the run.
- If all tools are direct (or none are deferred), the exposed list equals the
request's tools and no discovery tool is added. Reserved-name shadowing only
applies while exposure is enabled.

Both mechanisms follow [JiuwenSwarm](https://github.com/openJiuwen-ai/jiuwenswarm)'s
ideas (progressive tool disclosure via `tool_search`, large tool message
offloading and team token budgets); JiuwenSwarm is Apache-2.0 and only the
concepts were adapted — no code was copied.

### Tool Executor Bridge & Policy

`AgentRuntime` dispatches model tool calls through the erased `ToolExecutor`
interface. `AgentToolExecutor` (`tool_executor_bridge.zig`) wires that interface
to the `tooling` substrate so the same registry that serves CLI/MCP also serves
the agent loop:

- JSON arguments from the model are parsed with `std.json` and converted
  recursively into `core.validation.ValidationField` / `ValidationValue`
  (string, integer, float, bool, null, array, nested object), so the tool's
  declared parameter schema is validated by `ToolRunner` before the handler
  runs. Empty or `null` arguments mean "no parameters"; any other non-object
  JSON (for example a bare array) is rejected.
- Every call builds a `RequestContext` with `source` (default
  `.service`), `authority` (default `.public` — raise it only when the agent
  may call operator/admin tools) and an incrementing `request_id`
  (`agent-tool-N`). The tool's declared `authority` is enforced by
  `ToolRunner`.
- Failures on the runner boundary (unknown/invalid tool, schema validation,
  authority, handler failure) map onto `error.ToolExecutionRejected`; the
  runtime turns that into `error.ToolExecutionFailed`. Only
  `error.OutOfMemory` propagates unchanged.
- The returned slice is owned by the adapter and stays valid until the next
  `execute` or `deinit`; the runtime copies it immediately.

`ToolPolicy` gates each call before the runner is touched: `denied` wins over
everything, a non-null `allowed` is a strict allowlist (exact tool ids), and an
optional `approve(ctx, tool_name, arguments_json) bool` callback can reject a
call based on the raw arguments (for example a host-confirmation hook).

```zig
var executor = AgentToolExecutor.initPolicy(allocator, &runner, .{
    .allowed = &.{ "weather.get", "repo.health" },
    .denied = &.{"shell.exec"},
    .approve = approveTool, // optional host confirmation hook
});
defer executor.deinit();

var runtime = AgentRuntime.init(allocator, provider.provider(), .{});
runtime.setToolExecutor(executor.executor());
```

`examples/agent_runtime_demo.zig` runs the full loop offline: a scripted
`EchoProvider` asks for `weather.get`, the adapter validates and executes it
through `ToolRegistry` + `ToolRunner`, and the runtime feeds the JSON result
back to the provider for the final answer.

## Runtime Agent (Swarm ⇄ Runtime)

`RuntimeAgent` connects both substrates: a `Swarm` decides *who* works on a
task, an `AgentRuntime` decides *how* one agent works.

```zig
fn buildMessages(ctx: ?*anyopaque, task: SwarmTask, allocator: std.mem.Allocator) anyerror![]Message {
    // Prompt assembly stays in the product layer.
    const messages = try allocator.alloc(Message, 1);
    messages[0] = .{ .role = .user, .content = try std.fmt.allocPrint(allocator, "{s}", .{task.instruction}) };
    return messages;
}

var agent = RuntimeAgent.init(allocator, &runtime, .{ .build = buildMessages }, "some-model", "planner");
try swarm.register(agent.asSwarmAgent());
```

The task-only builder keeps prompts independent of the strategy. For
sequential/debate chaining, supply `build_with_context` instead: it receives the
full `SwarmContext` so product code can read `previous_output`, `round`, `role`
and the shared blackboard while assembling messages. When both builders are
set, `build_with_context` wins; when neither is set the agent fails with
`MessageBuilderMissing`. The builder owns the messages it returns; the adapter
releases them after the run.

## Swarm Coordination

A swarm runs a group of agents on one task. The framework owns the
coordination; every agent is supplied by the caller, so the agents themselves
may be provider-backed, scripted, or anything else.

```zig
const MyAgent = struct {
    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        // ctx.task, ctx.blackboard, ctx.previous_output, ctx.round
        return ctx.allocator.dupe(u8, "answer");
    }
};

var swarm = Swarm.init(allocator);
swarm.strategy = .fan_out;
swarm.parallel = true; // fan_out/vote on worker threads
swarm.event_bus = bus.asEventBus();
try swarm.register(.{ .role = "planner", .ptr = @ptrCast(&agent), .vtable = &.{ .run = MyAgent.run } });

var result = try swarm.run(.{ .id = "t1", .instruction = "design a rollout plan" });
defer result.deinit(allocator);
```

### Strategies

| Strategy | Behaviour |
|----------|-----------|
| `sequential` | Agents run one after another; each sees the previous output. |
| `fan_out` | Every agent works on the task independently (parallel when `parallel = true`). |
| `debate` | Like sequential, repeated for up to `max_rounds` rounds; each round continues from the previous round's last output and stops early once every agent (at least two) produces the same text (`stop_on_consensus = true`). |
| `vote` | Fan out (parallel when `parallel = true`), then the swarm picks the majority output; ties resolve to the earliest registered output. |

### Parallel fan-out

Set `swarm.parallel = true` to run `fan_out` and `vote` agents on worker
threads. Outputs and failures are assembled in registration order regardless
of completion order, so results stay deterministic. If the OS refuses a worker
thread, that agent runs inline instead of failing the run. Parallel runs
require thread-safe agents and a thread-safe allocator (for example
`std.heap.smp_allocator`); `sequential` and `debate` always stay in order
because each agent depends on the previous output.

Set `swarm.max_concurrency` to bound the worker threads of a parallel run:
`0` (default) starts one thread per runnable agent, `1` runs the runnable
agents inline on the calling thread (no worker threads), and `2..N` uses a
pull-based pool of at most `N` workers. Outputs and failures still keep
registration order, and roles skipped on resume never occupy a worker slot.
`swarm.agent.started` events are emitted from the main thread in registration
order before dispatch; worker threads never touch the event bus. If a worker
thread cannot be spawned, the calling thread helps run the remaining jobs
inline (and already spawned workers are still joined), so the concurrency cap
can be exceeded only along that spawn-failure fallback path.

### Blackboard

The blackboard is a shared key/value store that every agent of a run can read
and write. It copies both keys and values (the caller's buffers may be reused
immediately), serializes access with a mutex so parallel agents can share it,
and supports `remove`:

```zig
try ctx.blackboard.put("last_role", self.role);
const previous = ctx.blackboard.get("last_role");
_ = ctx.blackboard.remove("last_role");
```

### Aggregation

The consensus is produced by an `Aggregator`. Two implementations ship with the
framework and are exported from the package roots (`ConcatenateAggregator`,
`MajorityVoteAggregator`); products can supply their own. Without an explicit
aggregator, `vote` uses the majority vote (deterministic tie-break: earliest
registered output wins) and every other strategy concatenates the outputs.

### Failure handling

A failing agent does not abort the swarm by default:

| Setting | Effect |
|---------|--------|
| `max_attempts` | How often a failing agent is retried (default 1). |
| `continue_on_error` | `false` makes the first failure abort the whole run. |
| `stop_on_consensus` | Debate early stop when all agents agree (default `true`, needs >= 2 agents). |
| `parallel` | Run `fan_out`/`vote` agents concurrently (default `false`). |
| `cancel()` / `error.AgentCancelled` | Cooperative cancellation aborts with `error.SwarmCancelled` regardless of `continue_on_error`. |

Failures are reported in `SwarmRunResult.failed` (role, error name and
`attempts`) instead of being swallowed. `AgentOutput` also records the
`round` it was produced in and the `attempts` the agent needed.

### Token budget & shared output cap

`Swarm` can bound the tokens a run may spend and the amount of previous output
forwarded between agents (ideas adapted from JiuwenSwarm's team token budget):

```zig
var swarm = Swarm.init(allocator);
swarm.strategy = .sequential;
swarm.token_budget = 500_000;          // 0 = unlimited (usage is still tracked)
swarm.max_shared_output_bytes = 8_000; // 0 = unlimited
```

- `TokenBudget` is a thread-safe counter shared by one run and exposed on
`SwarmContext.budget`. Agents report usage with `ctx.chargeTokens(tokens)`
(`RuntimeAgent` automatically charges `AgentRunResult.usage.total()`).
- Once the budget is exhausted, the swarm stops scheduling further agents or
debate rounds and returns the partial result; `SwarmRunResult.budget_exhausted`
is true when the shared budget was exhausted during the run and `tokens_used`
reports what agents charged during this run. Already running agents are never
interrupted. Parallel `fan_out` jobs that have not started are skipped
(emitting `swarm.agent.skipped`); an event `swarm.budget_exhausted` is
published with `task`, `used` and `limit`.
- Unlimited runs still create a budget with a very large limit so
`tokens_used` reports usage whenever agents charge it; `budget_exhausted`
stays false.
- Only agents that report usage are counted: `RuntimeAgent` charges
`AgentRunResult.usage.total()` automatically (`HttpProvider` and
`AnthropicProvider` parse provider usage; `EchoProvider` reports a fixed 1+1
per call). Custom agents must call `ctx.chargeTokens`; without it the budget
cannot see their tokens. The ceiling is checked between dispatches — one
agent call can overshoot it, and an unbounded parallel `fan_out` may start every
job before any charge lands.
- `max_shared_output_bytes` caps only the `SwarmContext.previous_output` view
handed to the next agent/round in `sequential` and `debate`: the tail is kept
(UTF-8 safe) with a leading `[...N bytes omitted...]` marker. Recorded outputs
and snapshots keep their full content.
- The budget is per run and is not serialized in `SwarmSnapshot`; a resumed
run starts with a fresh budget. A nested `SwarmTeam` shares the parent's
budget (via `Swarm.runWithBudget`), so the ceiling configured on the outer
swarm also bounds child-team tokens.

### Cancellation

Every `Swarm` owns a `CancelToken` that is handed to each agent through
`SwarmContext.cancel`; agents poll it with `ctx.isCancelled()`. `Swarm.cancel()`
is thread-safe and may be called from another thread or from inside an agent.
A cooperative agent stops early by returning `error.AgentCancelled`; the swarm
then always aborts with `error.SwarmCancelled` (regardless of
`continue_on_error`), emits `swarm.cancelled` and releases any worker outputs.
`run` resets the token when a new run starts, so a stale cancel flag never
blocks the next run.

```zig
const Agent = struct {
    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        _ = ptr;
        if (ctx.isCancelled()) return error.AgentCancelled;
        // ... do work, checking ctx.isCancelled() between steps ...
        return ctx.allocator.dupe(u8, "done");
    }
};
// From another thread, or from an agent that changes the plan:
swarm.cancel();
```

### Snapshots and resuming

`SwarmSnapshot` captures the outputs, failures and round count of a run. It
deep-copies everything it owns, survives a `toJson` / `fromJson` round trip
(`SwarmSnapshotError.InvalidSnapshot` for malformed documents), and can be
restored into another process:

```zig
var snapshot = try SwarmSnapshot.fromResult(allocator, task.id, swarm.strategy, &result);
defer snapshot.deinit(allocator);
const json = try snapshot.toJson(allocator); // persist in the product layer

// later, possibly after a restart:
var loaded = try SwarmSnapshot.fromJson(allocator, json);
defer loaded.deinit(allocator);
var resumed = try swarm.runResuming(task, &loaded);
defer resumed.deinit(allocator);
```

`runResuming` validates that the snapshot belongs to the same task id
(`error.SnapshotTaskMismatch`) and strategy
(`error.SnapshotStrategyMismatch`), then applies strategy-specific rules:

| Strategy | Resume behaviour |
|----------|------------------|
| `sequential` | The completed prefix is reused (its last recorded content becomes `previous_output`); at the first missing or failed role the chain breaks and that role plus every later role run again. |
| `fan_out` / `vote` | Same skip rule; parallel runs do not spawn workers for completed roles. Outputs stay in registration order. |
| `debate` | The recorded transcript and failure ledger are carried over and the debate continues from `snapshot.rounds` up to `max_rounds` (raise `max_rounds` to extend a finished debate). |

The blackboard is per-run scratch and is not part of a snapshot; resumed agents
start with an empty blackboard. Skipped roles emit `swarm.agent.skipped`, and
the `swarm.started` payload carries `"resumed":"true"`. Recorded outputs whose
role is not registered in the resumed swarm are ignored by `sequential`,
`fan_out` and `vote`; the resumed run is defined by the currently registered
agents. Outputs carried over from a resumed `debate` borrow their `role` strings
from the snapshot, so keep the snapshot alive until the resumed result is
released (free the result before the snapshot).

### Team composition (hierarchical swarms)

`SwarmTeam` (`src/agentkit/swarm_team.zig`) adapts a child `*Swarm` to the
`SwarmAgent` interface so a parent swarm can treat a whole sub-swarm as one
participant (supervisor / team-of-teams composition):

```zig
var review_swarm = Swarm.init(allocator);
review_swarm.strategy = .vote;
try review_swarm.register(reviewer_a);
try review_swarm.register(reviewer_b);

var team = SwarmTeam{
    .swarm = &review_swarm,
    .role = "reviewers",
    .label = "Review Team",
    .include_previous = true, // forward parent previous_output as JSON context
};
try parent.register(team.agent());
```

- The child swarm is borrowed and must outlive the team. Child results are
  released with the child's allocator; the text returned to the parent is
  copied with the parent context's allocator.
- The team returns the child's `consensus`. With `include_previous = true` and a
  parent `previous_output`, the nested task's `context_json` becomes
  `{"previous_output": <json string>}` (escaped through `std.json`); without a
  previous output the parent task is forwarded unchanged.
- Child failures flow through the parent's normal failure handling
  (`max_attempts`, `continue_on_error`, `failed` ledger). A cancelled child maps
  to `error.AgentCancelled`, so the parent aborts with `error.SwarmCancelled`.
  When the parent context carries a token budget, the child run shares it
  (`Swarm.runWithBudget`) so nested agents charge the parent's ceiling.
- Parent cancellation is checked before and after the child run; a running
  child is not preempted — call `team.swarm.cancel()` to cancel the child's own
  cooperative token.

### Observability

A swarm publishes `swarm.started` (with a `resumed` flag),
`swarm.agent.started`, `swarm.agent.skipped`, `swarm.agent.failed` (with an
`error` field), `swarm.agent.completed`, `swarm.budget_exhausted` (with `used`
and `limit`), `swarm.cancelled` and `swarm.completed` on the runtime event bus;
payloads are JSON objects with string fields. Publication is observer-style: a
failing event bus never aborts a run — it sets `swarm.degraded` and increments
`swarm.dropped_events`.

## Built-in Providers

Two providers ship with the framework so the runtime, the swarm and the
examples can run without a network or an API key.

### EchoProvider

A deterministic provider driven by a script of responses: while the script
still has tool calls, the runtime executes them and asks again; once the
script is exhausted the provider returns its final answer.

```zig
const script = [_]ScriptedResponse{
    .{ .tool_calls = &.{.{ .id = "call_1", .name = "weather.get", .arguments = "{\"city\":\"Zagreb\"}" }} },
    .{ .content = "The weather in Zagreb is sunny." },
};
var provider = EchoProvider.init(allocator, &script);
var runtime = AgentRuntime.init(allocator, provider.provider(), .{});
```

### HttpProvider

An OpenAI-compatible provider that posts chat completions over HTTP. It takes
an `HttpProviderConfig` (base URL, headers, name, retry policy) and maps the
request and response onto the `LlmProvider` interface.

- **Real streaming**: `completeStream` sends `"stream": true` and parses
  server-sent events (`choices[0].delta.content` / `delta.tool_calls`, ended by
  `data: [DONE]`) incrementally: chunks are consumed through
  `HttpClient.sendStream` and complete lines are parsed as they arrive, so
  content deltas reach the callback before the next chunk is sent. Partial
  lines split across chunks are reassembled. Tool call deltas are accumulated
  into complete `ToolCall`s on the returned response. Servers that ignore
  `stream` and answer with regular JSON are buffered and parsed transparently
  as a single-chunk stream.
- **Retries with exponential backoff**: HTTP 429, 5xx and transport failures
  are retried according to `HttpProviderConfig.retry`:
  `retries` (default 2), `base_delay_ms` (default 200, doubles per attempt),
  `max_delay_ms` (default 5000) and an optional `clock` used to sleep. When
  `clock` is null the provider retries immediately (deterministic tests).
  Non-transient 4xx responses fail without retrying.
- **JSON escaping** is delegated to `std.json` (`std.json.fmt`); request
  bodies are never assembled with hand-rolled escaping.

> Transport note: `completeStream` uses `effects.HttpClient.sendStream`,
> which delivers 2xx body bytes to a `StreamSink` as they arrive.
> `NativeHttpClient` implements `send_stream` by forwarding bytes from the
> HTTP response reader through an unbuffered writer without buffering the body
> or the writer, so every decoded chunk (including a small SSE event) reaches
> the sink immediately rather than at end of stream; non-2xx responses never
> reach the sink.
> Injected clients that only implement `send` keep working: `sendStream`
> falls back to buffering the body and pushing it as one chunk. Streaming
> retries happen only before any chunk is delivered, so a delta already handed
> to the callback is never replayed.

```zig
var provider = HttpProvider.init(allocator, http_client, .{
    .base_url = "https://api.example.com/v1",
    .headers = &.{.{ .name = "Authorization", .value = "Bearer <key>" }},
    .retry = .{ .retries = 2, .base_delay_ms = 200, .clock = native_clock.clock() },
});
var response = try provider.completeStream(request, callback);
defer response.deinit();
```

### AnthropicProvider

`AnthropicProvider` speaks the Anthropic Messages API
(`POST {base_url}/v1/messages`) over an injected `HttpClient`. It adds the
`content-type` and `anthropic-version` headers automatically; API keys stay in
`AnthropicConfig.headers` (`x-api-key`).

- Request translation: `system` messages collapse into the top-level `system`
  string, assistant tool calls become `tool_use` content blocks, tool results
  become `user` messages carrying a `tool_result` block.
- Response parsing: `text` blocks concatenate into `content`; `tool_use`
  blocks become `ToolCall`s with their `input` serialized to a JSON string;
  `usage.input_tokens` / `output_tokens` map onto `TokenUsage`.
- Streaming: `completeStream` handles `message_start`,
  `content_block_start`, `content_block_delta` (`text_delta` forwarded to the
  callback, `input_json_delta` accumulated into tool arguments),
  `message_delta` and `message_stop`.
- Retries: same policy knobs as `HttpProvider` (`retries`,
  `retry_base_delay_ms`, `retry_max_delay_ms`, optional `clock`).
- Streaming transport: same `HttpClient.sendStream` path and buffered-client
  fallback as `HttpProvider`. An Anthropic `error` event aborts the stream
  and surfaces `error.ProviderFailure`.

Testing note: `examples/agent_runtime_demo.zig` uses `EchoProvider` so it runs
offline; both HTTP providers are covered by unit tests against a stub
`HttpClient`, and `tests/integration.zig` exercises `HttpProvider` over a real
loopback socket (500 → 200 retry and incremental SSE delivery) so the
transport path is verified end to end.

## Experience Recorder

`ExperienceRecorder` closes the RSI loop by turning agent runs into
`evolution.Experience` entries in an experience store:

```zig
var recorder = ExperienceRecorder.init(allocator, store.asExperienceStore());
recorder.recordRun("run_1", .{
    .model = "echo-demo",
    .stop_reason = result.stop_reason,
    .iterations = result.iterations,
    .usage = result.usage,
    .tool_call_count = result.tool_invocations.len,
});
recorder.recordToolInvocation("run_1", invocation);
```

- The recorder is observer-style: store failures are swallowed and counted
  (`dropped`), they never fail the caller.
- `runOutcome` maps `AgentStopReason` to an experience outcome: completed ->
  success, budget exhausted -> partial, provider/tool failure -> failure.
- The runtime itself stays free of evolution dependencies; products choose
  what to record.

## RAG (Retrieval-Augmented Generation)

The `agentkit.rag` submodule provides the retrieval plumbing without owning a
model or a database: an `EmbeddingProvider` vtable, a `VectorStore` vtable with
a dependency-free `InMemoryVectorStore`, a text chunker and a `RagPipeline`
that composes them. Swapping either half for a production model provider or
database is a matter of supplying another implementation of the same vtable.

| Component | Types | Notes |
|-----------|-------|-------|
| Embeddings | `EmbeddingProvider`, `Embedding`, `EmbeddingError` | `embed(allocator, texts) ![]Embedding`, vectors are `[]f32`, release with `freeEmbeddings` |
| Hashing embedder | `HashingEmbeddingProvider` | offline, deterministic; lowercase ASCII alphanumeric token hashing into `dimensions` signed buckets, L2-normalised |
| HTTP embedder | `HttpEmbeddingProvider`, `HttpEmbeddingConfig` | OpenAI-compatible `POST {base_url}/embeddings` over `HttpClient`; transient-failure retries; parses out-of-order `data[].embedding` by `index` |
| Vector store | `VectorStore`, `VectorRecord`, `VectorHit` | `upsert` replaces by id; `search(allocator, query, top_k)` returns best-first cosine hits; `count`; release hits with `freeHits` |
| In-memory store | `InMemoryVectorStore` | cosine similarity, dimension enforcement (`DimensionMismatch`), top-k clamping; `toJson` / `fromJson` JSON snapshots (restore validates before replacing, `VectorStoreSnapshotError.InvalidSnapshot`) |
| Chunking | `chunkText`, `ChunkOptions`, `freeChunks` | `max_chars` + `overlap`; prefers the last whitespace inside the window; rejects `max_chars == 0` or `overlap >= max_chars` (`InvalidOptions`) |
| Pipeline | `RagPipeline`, `RagError` | `indexDocument(doc_id, text)` chunks -> embeds -> upserts ids `{doc_id}#{index}` (re-indexing replaces chunks); `query(text, top_k)` embeds the query and searches |

```zig
var embedder = try HashingEmbeddingProvider.init(allocator, 64);
defer embedder.deinit();
var raw_store = InMemoryVectorStore.init(allocator);
defer raw_store.deinit();
var pipeline = RagPipeline.init(allocator, embedder.provider(), raw_store.store(), .{});

_ = try pipeline.indexDocument("zig", "Zig is a systems programming language...");
const hits = try pipeline.query("zig memory safety", 2);
defer RagPipeline.freeHits(allocator, hits);
```

The pipeline borrows both collaborators; the caller owns their lifetimes.
`InMemoryVectorStore.toJson` / `fromJson` persist and reload the index as a
JSON snapshot (for example on disk from the product layer); the `VectorStore`
vtable stays the extension point for external databases. Serving an HTTP
retrieval API or feeding hits into prompt assembly are product-layer concerns.
`examples/rag_demo.zig` runs the offline hashing path end to end.
