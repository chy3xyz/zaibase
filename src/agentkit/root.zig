const std = @import("std");

pub const MODULE_NAME = "agentkit";
pub const provider_types = @import("provider_types.zig");
pub const provider_registry = @import("provider_registry.zig");
pub const llm_provider = @import("llm_provider.zig");
pub const runtime = @import("runtime.zig");
pub const context_policy = @import("context_policy.zig");
pub const tool_exposure = @import("tool_exposure.zig");
pub const swarm = @import("swarm.zig");
pub const swarm_team = @import("swarm_team.zig");
pub const runtime_agent = @import("runtime_agent.zig");
pub const tool_executor_bridge = @import("tool_executor_bridge.zig");
pub const experience_recorder = @import("experience_recorder.zig");
pub const echo_provider = @import("providers/echo.zig");
pub const http_provider = @import("providers/http.zig");
pub const anthropic_provider = @import("providers/anthropic.zig");
pub const rag = @import("rag/root.zig");

pub const ProviderDefinition = provider_types.ProviderDefinition;
pub const ProviderHealth = provider_types.ProviderHealth;
pub const ProviderHealthState = provider_types.ProviderHealthState;
pub const ProviderModelInfo = provider_types.ProviderModelInfo;
pub const ProviderRegistry = provider_registry.ProviderRegistry;

pub const LlmProvider = llm_provider.LlmProvider;
pub const ProviderError = llm_provider.ProviderError;
pub const Message = llm_provider.Message;
pub const ToolCall = llm_provider.ToolCall;
pub const TokenUsage = llm_provider.TokenUsage;
pub const CompletionRequest = llm_provider.CompletionRequest;
pub const CompletionResponse = llm_provider.CompletionResponse;
pub const StreamCallback = llm_provider.StreamCallback;
pub const ToolSchema = llm_provider.ToolSchema;

pub const AgentRuntime = runtime.AgentRuntime;
pub const AgentRunError = runtime.AgentRunError;
pub const AgentRunRequest = runtime.AgentRunRequest;
pub const AgentRunResult = runtime.AgentRunResult;
pub const AgentStopReason = runtime.AgentStopReason;
pub const AgentToolInvocation = runtime.AgentToolInvocation;
pub const RuntimeConfig = runtime.RuntimeConfig;
pub const IterationBudget = runtime.IterationBudget;
pub const ContextCompaction = runtime.ContextCompaction;
pub const ToolExposure = runtime.ToolExposure;
pub const ContextWindow = runtime.ContextWindow;
pub const CallbackSurface = runtime.CallbackSurface;
pub const FallbackChain = runtime.FallbackChain;
pub const ToolExecutor = runtime.ToolExecutor;
pub const AgentToolExecutor = tool_executor_bridge.AgentToolExecutor;
pub const ToolPolicy = tool_executor_bridge.ToolPolicy;
pub const ToolExecutionError = runtime.ToolExecutionError;
pub const TurnResult = runtime.TurnResult;

pub const Swarm = swarm.Swarm;
pub const TokenBudget = swarm.TokenBudget;
pub const SwarmAgent = swarm.SwarmAgent;
pub const SwarmContext = swarm.SwarmContext;
pub const SwarmTask = swarm.SwarmTask;
pub const SwarmStrategy = swarm.SwarmStrategy;
pub const SwarmRunResult = swarm.SwarmRunResult;
pub const SwarmSnapshot = swarm.SwarmSnapshot;
pub const SwarmSnapshotError = swarm.SwarmSnapshotError;
pub const CancelToken = swarm.CancelToken;
pub const SwarmTeam = swarm_team.SwarmTeam;
pub const AgentOutput = swarm.AgentOutput;
pub const Aggregator = swarm.Aggregator;
pub const ConcatenateAggregator = swarm.ConcatenateAggregator;
pub const MajorityVoteAggregator = swarm.MajorityVoteAggregator;
pub const Blackboard = swarm.Blackboard;
pub const AgentFailure = swarm.AgentFailure;
pub const RuntimeAgent = runtime_agent.RuntimeAgent;
pub const ExperienceRecorder = experience_recorder.ExperienceRecorder;
pub const RunRecordInput = experience_recorder.RunRecordInput;
pub const runOutcome = experience_recorder.runOutcome;
pub const MessageBuilder = runtime_agent.MessageBuilder;
pub const EchoProvider = echo_provider.EchoProvider;
pub const ScriptedResponse = echo_provider.ScriptedResponse;
pub const HttpProvider = http_provider.HttpProvider;
pub const HttpProviderConfig = http_provider.HttpProviderConfig;
pub const HttpRetryConfig = http_provider.RetryConfig;
pub const HttpProviderError = http_provider.HttpProviderError;
pub const AnthropicProvider = anthropic_provider.AnthropicProvider;
pub const AnthropicConfig = anthropic_provider.AnthropicConfig;
pub const AnthropicError = anthropic_provider.AnthropicError;

// RAG substrate
pub const Embedding = rag.Embedding;
pub const EmbeddingProvider = rag.EmbeddingProvider;
pub const EmbeddingError = rag.EmbeddingError;
pub const HashingEmbeddingProvider = rag.HashingEmbeddingProvider;
pub const HttpEmbeddingProvider = rag.HttpEmbeddingProvider;
pub const HttpEmbeddingConfig = rag.HttpEmbeddingConfig;
pub const VectorStore = rag.VectorStore;
pub const VectorRecord = rag.VectorRecord;
pub const VectorHit = rag.VectorHit;
pub const VectorStoreError = rag.VectorStoreError;
pub const VectorStoreSnapshotError = rag.VectorStoreSnapshotError;
pub const InMemoryVectorStore = rag.InMemoryVectorStore;
pub const ChunkOptions = rag.ChunkOptions;
pub const RagPipeline = rag.RagPipeline;
pub const RagError = rag.RagError;

pub const ModuleStage = enum { scaffold, evolving, stable };
pub const MODULE_STAGE: ModuleStage = .evolving;

test {
    std.testing.refAllDecls(@This());
}

test "agentkit scaffold exports are stable" {
    try std.testing.expectEqualStrings("agentkit", MODULE_NAME);
    try std.testing.expect(MODULE_STAGE == .evolving);
    try std.testing.expectEqualStrings("ready", ProviderHealthState.ready.asText());
}
