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
├── providers/http.zig   # HttpProvider: OpenAI-compatible HTTP provider
├── runtime.zig          # AgentRuntime: the execution loop
├── swarm.zig            # Swarm coordination substrate
└── experience_recorder.zig # ExperienceRecorder: runs -> evolution store
```

## Provider Interface

```zig
pub const LlmProvider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        complete: *const fn (ptr: *anyopaque, request: CompletionRequest) anyerror!CompletionResponse,
        completeStream: *const fn (ptr: *anyopaque, request: CompletionRequest, callback: StreamCallback) anyerror!CompletionResponse,
        name: *const fn (ptr: *anyopaque) []const u8,
        deinit: *const fn (ptr: *anyopaque) void,
    };
};
```

A `CompletionResponse` owns an arena; everything it returns is only valid until
`deinit()` is called.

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
  progress, thinking and stream deltas.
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
fires the `on_compress` callback. It never compresses on its own — dropping or
summarizing history is a product-layer decision. The demo
(`examples/agent_runtime_demo.zig`) wires a small window and prints how often
the callback fired.

Result:

```zig
pub const AgentRunResult = struct {
    content: ?[]u8 = null,
    iterations: u32 = 0,
    usage: llm.TokenUsage = .{},
    stop_reason: AgentStopReason = .completed, // completed | budget_exhausted | provider_error | tool_failed
    tool_invocations: []AgentToolInvocation = &.{},
};
```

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

The builder owns the messages it returns; the adapter releases them after the
run.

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
swarm.event_bus = bus.asEventBus();
try swarm.register(.{ .role = "planner", .ptr = @ptrCast(&agent), .vtable = &.{ .run = MyAgent.run } });

var result = try swarm.run(.{ .id = "t1", .instruction = "design a rollout plan" });
defer result.deinit(allocator);
```

### Strategies

| Strategy | Behaviour |
|----------|-----------|
| `sequential` | Agents run one after another; each sees the previous output. |
| `fan_out` | Every agent works on the task independently. |
| `debate` | Like sequential, repeated for `max_rounds` rounds. |
| `vote` | Fan out, then the swarm picks the majority output. |

### Blackboard

The blackboard is a shared, owned key/value store that every agent of a run can
read and write:

```zig
try ctx.blackboard.put("last_role", self.role);
const previous = ctx.blackboard.get("last_role");
```

### Aggregation

The consensus is produced by an `Aggregator`. Two implementations ship with the
framework (`ConcatenateAggregator`, `MajorityVoteAggregator`); products can
supply their own. Without an explicit aggregator, `vote` uses the majority
vote and every other strategy concatenates the outputs.

### Failure handling

A failing agent does not abort the swarm by default:

| Setting | Effect |
|---------|--------|
| `max_attempts` | How often a failing agent is retried (default 1). |
| `continue_on_error` | `false` makes the first failure abort the whole run. |

Failures are reported in `SwarmRunResult.failed` (role + error name) instead
of being swallowed.

### Observability

A swarm publishes `swarm.started`, `swarm.agent.started`,
`swarm.agent.completed` and `swarm.completed` on the runtime event bus.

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
an `HttpProviderConfig` (base URL, API key, model) and maps the request and
response onto the `LlmProvider` interface.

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
