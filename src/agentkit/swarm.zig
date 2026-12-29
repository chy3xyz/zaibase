//! Swarm coordination substrate.
//!
//! Provides the mechanics a multi-agent ("swarm") runtime needs: a role
//! registry, a shared blackboard, dispatch strategies, and result aggregation.
//! It deliberately does **not** decide what an agent does — every agent is
//! supplied by the caller through a vtable, so prompt assembly, provider
//! routing and channel handling stay in the product layer.

const std = @import("std");
const core = @import("../core/root.zig");
const runtime = @import("../runtime/root.zig");

/// A unit of work handed to a swarm.
pub const SwarmTask = struct {
    /// Stable identifier of the task.
    id: []const u8,
    /// What the swarm should accomplish.
    instruction: []const u8,
    /// Optional structured context handed to the agents.
    context_json: []const u8 = "{}",
};

/// Shared scratch space visible to every agent of a run.
///
/// Keys and values are copied (the blackboard owns both). Access is
/// serialized with an atomic mutex so parallel `fan_out`/`vote` agents can
/// share a blackboard; values returned by `get` stay valid until the key is
/// replaced or removed, or the blackboard is deinitialized.
pub const Blackboard = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMap([]u8),
    mutex: std.atomic.Mutex = .unlocked,

    pub fn init(allocator: std.mem.Allocator) Blackboard {
        return .{ .allocator = allocator, .entries = std.StringHashMap([]u8).init(allocator) };
    }

    pub fn deinit(self: *Blackboard) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.entries.deinit();
    }

    fn lock(self: *Blackboard) void {
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    /// Store a value; the blackboard takes ownership of copies of both the
    /// key and the value.
    pub fn put(self: *Blackboard, key: []const u8, value: []const u8) !void {
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);

        self.lock();
        defer self.mutex.unlock();

        if (self.entries.fetchRemove(key)) |previous| {
            self.allocator.free(previous.key);
            self.allocator.free(previous.value);
        }
        try self.entries.put(owned_key, owned_value);
    }

    pub fn get(self: *const Blackboard, key: []const u8) ?[]const u8 {
        const mutex: *std.atomic.Mutex = @constCast(&self.mutex);
        while (!mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer mutex.unlock();
        return self.entries.get(key);
    }

    /// Remove a key; returns true when the key existed.
    pub fn remove(self: *Blackboard, key: []const u8) bool {
        self.lock();
        defer self.mutex.unlock();
        if (self.entries.fetchRemove(key)) |previous| {
            self.allocator.free(previous.key);
            self.allocator.free(previous.value);
            return true;
        }
        return false;
    }

    pub fn count(self: *const Blackboard) usize {
        const mutex: *std.atomic.Mutex = @constCast(&self.mutex);
        while (!mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer mutex.unlock();
        return self.entries.count();
    }
};

/// Cooperative cancellation flag shared between a swarm and its agents.
///
/// The swarm owns one token per instance. `Swarm.cancel()` flips the flag and
/// is safe to call from any thread (or from inside an agent); agents observe
/// it through `SwarmContext.isCancelled()` and should return
/// `error.AgentCancelled` to stop early. `Swarm.run` resets the flag when a
/// new run starts.
pub const CancelToken = struct {
    flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Request cancellation.
    pub fn cancel(self: *CancelToken) void {
        self.flag.store(true, .release);
    }

    /// Clear the flag.
    pub fn reset(self: *CancelToken) void {
        self.flag.store(false, .release);
    }

    /// True once cancellation was requested.
    pub fn isCancelled(self: *const CancelToken) bool {
        return self.flag.load(.acquire);
    }
};

/// Shared, thread-safe token budget for one swarm run.
///
/// Agents report the provider tokens they consumed through
/// `SwarmContext.chargeTokens` (or `charge` on this pointer). The swarm stops
/// scheduling more agents/rounds once `exhausted()` is true; an agent that is
/// already running is never interrupted.
pub const TokenBudget = struct {
    limit: u64,
    used: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init(limit: u64) TokenBudget {
        return .{ .limit = limit };
    }

    /// Add consumed tokens; returns the new total.
    pub fn charge(self: *TokenBudget, tokens: u64) u64 {
        return self.used.fetchAdd(tokens, .acq_rel) + tokens;
    }

    pub fn usedTokens(self: *const TokenBudget) u64 {
        return self.used.load(.acquire);
    }

    pub fn remaining(self: *const TokenBudget) u64 {
        const used = self.usedTokens();
        return if (used >= self.limit) 0 else self.limit - used;
    }

    pub fn exhausted(self: *const TokenBudget) bool {
        return self.usedTokens() >= self.limit;
    }
};

/// Everything an agent needs to answer one task.
pub const SwarmContext = struct {
    allocator: std.mem.Allocator,
    /// The task being solved.
    task: SwarmTask,
    /// Shared scratch space for the whole run.
    blackboard: *Blackboard,
    /// Output of the previous agent, when the strategy chains agents.
    previous_output: ?[]const u8 = null,
    /// Zero based round index (debate strategy).
    round: usize = 0,
    /// Role of the agent that is about to run.
    role: []const u8 = "",
    /// Cancellation token of the current run (null when the context was built
    /// outside `Swarm`; treated as "not cancelled").
    cancel: ?*const CancelToken = null,
    /// Shared token budget of the current run. Always present for contexts
    /// created by `Swarm.run` (unlimited runs use a very large limit so usage
    /// is still accounted in `SwarmRunResult.tokens_used`); null for contexts
    /// built outside `Swarm`.
    budget: ?*TokenBudget = null,

    /// True when the owner of the run called `Swarm.cancel()`.
    pub fn isCancelled(self: *const SwarmContext) bool {
        const token = self.cancel orelse return false;
        return token.isCancelled();
    }

    /// Report provider token usage to the shared budget (no-op without one).
    pub fn chargeTokens(self: *const SwarmContext, tokens: u64) void {
        const budget = self.budget orelse return;
        _ = budget.charge(tokens);
    }

    /// True when the shared token budget is exhausted.
    pub fn budgetExhausted(self: *const SwarmContext) bool {
        const budget = self.budget orelse return false;
        return budget.exhausted();
    }
};

/// A key/value pair of a swarm event payload.
pub const EventPair = struct {
    key: []const u8,
    value: []const u8,
};

/// A participant of a swarm.
pub const SwarmAgent = struct {
    /// Stable role identifier, e.g. "planner" or "critic".
    role: []const u8,
    /// Human readable label (optional).
    label: []const u8 = "",
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        run: *const fn (ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8,
    };

    /// Execute one task. The returned buffer is owned by the caller.
    pub fn run(self: SwarmAgent, ctx: *const SwarmContext) anyerror![]u8 {
        return self.vtable.run(self.ptr, ctx);
    }
};

/// How a swarm distributes work and reaches a conclusion.
pub const SwarmStrategy = enum {
    /// One agent after another; each sees the previous agent's output.
    sequential,
    /// Every agent works on the task independently.
    fan_out,
    /// Every agent reviews the previous agent's output and refines it.
    debate,
    /// Every agent works independently, the swarm votes on the outputs.
    vote,
};

/// Output of a single agent.
pub const AgentOutput = struct {
    role: []const u8,
    content: []u8,
    /// Debate round the output was produced in (0 for single-round
    /// strategies).
    round: usize = 0,
    /// Attempts the agent needed before producing this output (>= 1).
    attempts: u32 = 1,

    pub fn deinit(self: *AgentOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

/// Turns the agent outputs into a single conclusion.
pub const Aggregator = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        aggregate: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, outputs: []const AgentOutput) anyerror![]u8,
    };

    pub fn aggregate(self: Aggregator, allocator: std.mem.Allocator, outputs: []const AgentOutput) anyerror![]u8 {
        return self.vtable.aggregate(self.ptr, allocator, outputs);
    }
};

/// Joins every output with a separator.
pub const ConcatenateAggregator = struct {
    separator: []const u8 = "\n---\n",

    const Self = @This();

    pub fn aggregate(self: Self, allocator: std.mem.Allocator, outputs: []const AgentOutput) ![]u8 {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buffer.deinit(allocator);

        for (outputs, 0..) |output, index| {
            if (index > 0) try buffer.appendSlice(allocator, self.separator);
            try buffer.appendSlice(allocator, output.content);
        }

        return buffer.toOwnedSlice(allocator);
    }
};

/// Picks the output that the majority of agents agreed on.
///
/// Ties are resolved deterministically: the earliest output (registration
/// order) among the outputs with the highest count wins.
pub const MajorityVoteAggregator = struct {
    const Self = @This();

    pub fn aggregate(_: Self, allocator: std.mem.Allocator, outputs: []const AgentOutput) ![]u8 {
        if (outputs.len == 0) return allocator.dupe(u8, "");

        var counts = std.StringHashMap(usize).init(allocator);
        defer counts.deinit();

        for (outputs) |output| {
            const entry = try counts.getOrPut(output.content);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }

        // The map has no stable order, so walk the outputs in registration
        // order and keep the first output that reaches the highest count.
        var best: []const u8 = outputs[0].content;
        var best_count: usize = 0;
        for (outputs) |output| {
            const count = counts.get(output.content) orelse 0;
            if (count > best_count) {
                best_count = count;
                best = output.content;
            }
        }

        return allocator.dupe(u8, best);
    }
};

/// An agent that did not produce an output.
pub const AgentFailure = struct {
    role: []u8,
    error_name: []u8,
    /// Number of attempts made before the failure was recorded.
    attempts: u32 = 1,

    pub fn deinit(self: *AgentFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.role);
        allocator.free(self.error_name);
    }
};

/// Result of one successful agent run (`runAgent` internal shape).
const AgentRunOutcome = struct {
    content: []u8,
    attempts: u32,
};

/// Outcome of an agent executed by a parallel worker.
const ParallelOutcome = struct {
    content: ?[]u8 = null,
    err: ?anyerror = null,
    attempts: u32 = 0,
    budget_exhausted: bool = false,
};

/// One unit of work for `runFanOutParallel`. Lives in a heap array so the
/// worker thread can borrow a stable pointer until it is joined.
const ParallelJob = struct {
    agent: SwarmAgent,
    ctx: SwarmContext,
    budget: *TokenBudget,
    max_attempts: u32,
    /// True when the role was already completed in a resumed snapshot.
    skip: bool = false,
    outcome: ParallelOutcome = .{},
    thread: ?std.Thread = null,

    fn run(job: *ParallelJob) void {
        var attempt: u32 = 0;
        while (attempt < job.max_attempts) : (attempt += 1) {
            if (job.ctx.isCancelled()) {
                job.outcome.attempts = attempt;
                job.outcome.err = error.SwarmCancelled;
                return;
            }
            if (job.budget.exhausted()) {
                job.outcome.attempts = attempt;
                job.outcome.budget_exhausted = true;
                return;
            }
            job.outcome.attempts = attempt + 1;
            const content = job.agent.run(&job.ctx) catch |err| {
                job.outcome.err = err;
                continue;
            };
            job.outcome.content = content;
            job.outcome.err = null;
            return;
        }
    }
};

/// Result of a swarm run.
pub const SwarmRunResult = struct {
    /// Output of every agent that took part.
    outputs: []AgentOutput = &.{},
    /// Aggregated conclusion, when the swarm produced one.
    consensus: ?[]u8 = null,
    /// Number of rounds that were executed.
    rounds: usize = 0,
    /// Agents that failed, when the swarm continued after a failure.
    failed: []AgentFailure = &.{},
    /// True when the run stopped scheduling further agents/rounds because the
    /// shared token budget was exhausted.
    budget_exhausted: bool = false,
    /// Tokens reported by agents to the shared budget during the run (0 when
    /// agents did not report usage).
    tokens_used: u64 = 0,

    pub fn deinit(self: *SwarmRunResult, allocator: std.mem.Allocator) void {
        for (self.outputs) |*output| output.deinit(allocator);
        allocator.free(self.outputs);
        for (self.failed) |*failure| failure.deinit(allocator);
        allocator.free(self.failed);
        if (self.consensus) |consensus| allocator.free(consensus);
    }
};

/// Errors reported when (de)serializing a swarm snapshot.
pub const SwarmSnapshotError = error{
    /// The snapshot document is malformed or inconsistent.
    InvalidSnapshot,
} || std.mem.Allocator.Error;

/// Persisted progress of one swarm run.
///
/// A snapshot captures the outputs, failures and round count of a run so a
/// later run can pick up where this one stopped (`Swarm.runResuming`). It owns
/// all of its strings; release it with `deinit`.
pub const SwarmSnapshot = struct {
    task_id: []u8,
    strategy: SwarmStrategy,
    rounds: usize = 0,
    outputs: []AgentOutput = &.{},
    failed: []AgentFailure = &.{},

    /// Release the snapshot and every string it owns. Unlike `AgentOutput`,
    /// snapshot outputs own their role strings, so both fields are freed.
    pub fn deinit(self: *SwarmSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.task_id);
        for (self.outputs) |*output| {
            allocator.free(output.role);
            allocator.free(output.content);
        }
        allocator.free(self.outputs);
        for (self.failed) |*failure| failure.deinit(allocator);
        allocator.free(self.failed);
    }

    /// Capture a deep copy of a finished run result.
    pub fn fromResult(
        allocator: std.mem.Allocator,
        task_id: []const u8,
        strategy: SwarmStrategy,
        result: *const SwarmRunResult,
    ) SwarmSnapshotError!SwarmSnapshot {
        const task_copy = try allocator.dupe(u8, task_id);
        errdefer allocator.free(task_copy);

        const outputs = try allocator.alloc(AgentOutput, result.outputs.len);
        var built_outputs: usize = 0;
        errdefer {
            for (outputs[0..built_outputs]) |*output| {
                allocator.free(output.role);
                allocator.free(output.content);
            }
            allocator.free(outputs);
        }
        for (result.outputs, 0..) |output, index| {
            const role = try allocator.dupe(u8, output.role);
            errdefer allocator.free(role);
            const content = try allocator.dupe(u8, output.content);
            errdefer allocator.free(content);
            outputs[index] = .{
                .role = role,
                .content = content,
                .round = output.round,
                .attempts = output.attempts,
            };
            built_outputs += 1;
        }

        const failed = try allocator.alloc(AgentFailure, result.failed.len);
        var built_failed: usize = 0;
        errdefer {
            for (failed[0..built_failed]) |*failure| failure.deinit(allocator);
            allocator.free(failed);
        }
        for (result.failed, 0..) |failure, index| {
            const role = try allocator.dupe(u8, failure.role);
            errdefer allocator.free(role);
            const error_name = try allocator.dupe(u8, failure.error_name);
            errdefer allocator.free(error_name);
            failed[index] = .{
                .role = role,
                .error_name = error_name,
                .attempts = failure.attempts,
            };
            built_failed += 1;
        }

        return .{
            .task_id = task_copy,
            .strategy = strategy,
            .rounds = result.rounds,
            .outputs = outputs,
            .failed = failed,
        };
    }

    /// Serialize the snapshot as a JSON object through `std.json`.
    pub fn toJson(self: *const SwarmSnapshot, allocator: std.mem.Allocator) SwarmSnapshotError![]u8 {
        const OutputJson = struct {
            role: []const u8,
            content: []const u8,
            round: usize,
            attempts: u32,
        };
        const FailureJson = struct {
            role: []const u8,
            error_name: []const u8,
            attempts: u32,
        };
        const SnapshotJson = struct {
            task_id: []const u8,
            strategy: []const u8,
            rounds: usize,
            outputs: []OutputJson,
            failed: []FailureJson,
        };

        const outputs_json = try allocator.alloc(OutputJson, self.outputs.len);
        defer allocator.free(outputs_json);
        for (self.outputs, 0..) |output, index| {
            outputs_json[index] = .{
                .role = output.role,
                .content = output.content,
                .round = output.round,
                .attempts = output.attempts,
            };
        }
        const failed_json = try allocator.alloc(FailureJson, self.failed.len);
        defer allocator.free(failed_json);
        for (self.failed, 0..) |failure, index| {
            failed_json[index] = .{
                .role = failure.role,
                .error_name = failure.error_name,
                .attempts = failure.attempts,
            };
        }

        const payload: SnapshotJson = .{
            .task_id = self.task_id,
            .strategy = @tagName(self.strategy),
            .rounds = self.rounds,
            .outputs = outputs_json,
            .failed = failed_json,
        };
        return std.json.Stringify.valueAlloc(allocator, payload, .{});
    }

    /// Parse a snapshot produced by `toJson` (allocated with `allocator`).
    /// Malformed documents fail with `error.InvalidSnapshot` without leaking.
    pub fn fromJson(allocator: std.mem.Allocator, json: []const u8) SwarmSnapshotError!SwarmSnapshot {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSnapshot,
        };
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |object| object,
            else => return error.InvalidSnapshot,
        };
        const task_id = switch (root.get("task_id") orelse return error.InvalidSnapshot) {
            .string => |text| text,
            else => return error.InvalidSnapshot,
        };
        const strategy_name = switch (root.get("strategy") orelse return error.InvalidSnapshot) {
            .string => |text| text,
            else => return error.InvalidSnapshot,
        };
        const strategy: SwarmStrategy = if (std.mem.eql(u8, strategy_name, "sequential"))
            .sequential
        else if (std.mem.eql(u8, strategy_name, "fan_out"))
            .fan_out
        else if (std.mem.eql(u8, strategy_name, "debate"))
            .debate
        else if (std.mem.eql(u8, strategy_name, "vote"))
            .vote
        else
            return error.InvalidSnapshot;
        const rounds = try jsonUsize(root, "rounds");
        const outputs_json = switch (root.get("outputs") orelse return error.InvalidSnapshot) {
            .array => |array| array,
            else => return error.InvalidSnapshot,
        };
        const failed_json = switch (root.get("failed") orelse return error.InvalidSnapshot) {
            .array => |array| array,
            else => return error.InvalidSnapshot,
        };

        const task_copy = try allocator.dupe(u8, task_id);
        errdefer allocator.free(task_copy);

        var outputs_list: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs_list.items) |*output| {
                allocator.free(output.role);
                allocator.free(output.content);
            }
            outputs_list.deinit(allocator);
        }
        for (outputs_json.items) |item| {
            const object = switch (item) {
                .object => |object| object,
                else => return error.InvalidSnapshot,
            };
            const role = switch (object.get("role") orelse return error.InvalidSnapshot) {
                .string => |text| text,
                else => return error.InvalidSnapshot,
            };
            const content = switch (object.get("content") orelse return error.InvalidSnapshot) {
                .string => |text| text,
                else => return error.InvalidSnapshot,
            };
            const output_round = try jsonUsize(object, "round");
            const attempts = try jsonAttempts(object, "attempts");
            // Every recorded output must belong to a completed round; this
            // rejects `rounds: 0` documents with outputs and out-of-range
            // round indices from partially written snapshots.
            if (output_round >= rounds) return error.InvalidSnapshot;

            const role_copy = try allocator.dupe(u8, role);
            errdefer allocator.free(role_copy);
            const content_copy = try allocator.dupe(u8, content);
            errdefer allocator.free(content_copy);
            try outputs_list.append(allocator, .{
                .role = role_copy,
                .content = content_copy,
                .round = output_round,
                .attempts = attempts,
            });
        }

        var failed_list: std.ArrayListUnmanaged(AgentFailure) = .empty;
        errdefer {
            for (failed_list.items) |*failure| failure.deinit(allocator);
            failed_list.deinit(allocator);
        }
        for (failed_json.items) |item| {
            const object = switch (item) {
                .object => |object| object,
                else => return error.InvalidSnapshot,
            };
            const role = switch (object.get("role") orelse return error.InvalidSnapshot) {
                .string => |text| text,
                else => return error.InvalidSnapshot,
            };
            const error_name = switch (object.get("error_name") orelse return error.InvalidSnapshot) {
                .string => |text| text,
                else => return error.InvalidSnapshot,
            };
            const attempts = try jsonAttempts(object, "attempts");

            const role_copy = try allocator.dupe(u8, role);
            errdefer allocator.free(role_copy);
            const error_copy = try allocator.dupe(u8, error_name);
            errdefer allocator.free(error_copy);
            try failed_list.append(allocator, .{
                .role = role_copy,
                .error_name = error_copy,
                .attempts = attempts,
            });
        }

        const outputs = try outputs_list.toOwnedSlice(allocator);
        errdefer {
            for (outputs) |*output| {
                allocator.free(output.role);
                allocator.free(output.content);
            }
            allocator.free(outputs);
        }
        const failed = try failed_list.toOwnedSlice(allocator);

        return .{
            .task_id = task_copy,
            .strategy = strategy,
            .rounds = rounds,
            .outputs = outputs,
            .failed = failed,
        };
    }
};

fn jsonUsize(object: std.json.ObjectMap, key: []const u8) SwarmSnapshotError!usize {
    const value = object.get(key) orelse return error.InvalidSnapshot;
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else error.InvalidSnapshot,
        else => error.InvalidSnapshot,
    };
}

fn jsonAttempts(object: std.json.ObjectMap, key: []const u8) SwarmSnapshotError!u32 {
    const value = object.get(key) orelse return error.InvalidSnapshot;
    return switch (value) {
        .integer => |n| if (n >= 1 and n <= std.math.maxInt(u32)) @intCast(n) else error.InvalidSnapshot,
        else => error.InvalidSnapshot,
    };
}

/// Coordinates a group of agents on one task.
pub const Swarm = struct {
    allocator: std.mem.Allocator,
    agents: std.ArrayListUnmanaged(SwarmAgent) = .empty,
    strategy: SwarmStrategy = .fan_out,
    /// Aggregator used to produce the consensus.
    aggregator: ?Aggregator = null,
    /// Maximum number of rounds for the debate strategy.
    max_rounds: usize = 3,
    /// When true (and at least two agents are registered), the debate
    /// strategy stops after the first round in which every agent produced the
    /// same text.
    stop_on_consensus: bool = true,
    /// How often a failing agent is retried.
    max_attempts: u32 = 1,
    /// Whether one failing agent aborts the whole run.
    continue_on_error: bool = true,
    /// When true, `fan_out` and `vote` run their agents on worker threads
    /// concurrently (outputs and failures keep registration order). Agents
    /// must be thread-safe and the allocator must be thread-safe (for example
    /// `std.heap.smp_allocator`). `sequential` and `debate` always run in
    /// order because each agent depends on the previous output.
    parallel: bool = false,
    /// Maximum number of worker threads used by parallel `fan_out` / `vote`.
    /// Zero (default) means unbounded: one thread per runnable agent. `1` runs
    /// the runnable agents inline on the calling thread; `2..N` uses a fixed
    /// pull-based worker pool of that size.
    max_concurrency: usize = 0,
    /// Total token ceiling shared by every agent of a run (0 = unlimited).
    /// Agents report usage through `SwarmContext.chargeTokens`; the swarm
    /// stops dispatching further agents/rounds once the ceiling is reached
    /// (`SwarmRunResult.budget_exhausted`).
    token_budget: u64 = 0,
    /// Maximum bytes of `previous_output` handed to the next agent/round
    /// through `SwarmContext.previous_output` (0 = unlimited). Only the
    /// context view is capped: recorded outputs keep their full text.
    max_shared_output_bytes: usize = 0,
    event_bus: ?runtime.EventBus = null,
    logger: ?*core.logging.Logger = null,
    /// Set when event publication failed; observability failures never abort
    /// a run (observer pattern).
    degraded: bool = false,
    /// Number of events dropped because publication failed.
    dropped_events: usize = 0,
    /// Cooperative cancellation token shared with every `SwarmContext` of the
    /// current run. `cancel()` is thread-safe; each run resets it when it
    /// starts.
    cancel_token: CancelToken = .{},

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Self) void {
        self.agents.deinit(self.allocator);
    }

    /// Register an agent under its role. Roles must be unique.
    pub fn register(self: *Self, agent: SwarmAgent) !void {
        if (self.findRole(agent.role) != null) return error.DuplicateAgentRole;
        try self.agents.append(self.allocator, agent);
    }

    pub fn findRole(self: *const Self, role: []const u8) ?SwarmAgent {
        for (self.agents.items) |agent| {
            if (std.mem.eql(u8, agent.role, role)) return agent;
        }
        return null;
    }

    pub fn agentCount(self: *const Self) usize {
        return self.agents.items.len;
    }

    /// Request cooperative cancellation of the current run.
    ///
    /// Safe to call from any thread or from inside an agent. Agents observe
    /// the flag through `SwarmContext.isCancelled()`; the swarm checks it
    /// before dispatching work and stops with `error.SwarmCancelled`.
    pub fn cancel(self: *Self) void {
        self.cancel_token.cancel();
    }

    /// Run the swarm on a task and return the collected outputs.
    pub fn run(self: *Self, task: SwarmTask) !SwarmRunResult {
        return self.runInternal(task, null, null);
    }

    /// Run the swarm sharing an existing token budget (used by `SwarmTeam` so
    /// nested teams charge the parent run's budget). The caller owns `budget`;
    /// `self.token_budget` is ignored while a shared budget is supplied.
    pub fn runWithBudget(self: *Self, task: SwarmTask, budget: *TokenBudget) !SwarmRunResult {
        return self.runInternal(task, null, budget);
    }

    /// Resume a previous run from a snapshot.
    ///
    /// The snapshot must have been captured for the same task id and strategy
    /// (`error.SnapshotTaskMismatch` / `error.SnapshotStrategyMismatch`). For
    /// `sequential`, `fan_out` and `vote`, agents whose role already has a
    /// round-0 output are skipped and their recorded content is reused; other
    /// registered agents run again (including roles that failed before). For
    /// `debate`, the recorded transcript and failures are carried over and the
    /// debate continues from `snapshot.rounds` up to `max_rounds`. The
    /// blackboard is per-run scratch and is not part of a snapshot.
    pub fn runResuming(self: *Self, task: SwarmTask, snapshot: *const SwarmSnapshot) !SwarmRunResult {
        if (!std.mem.eql(u8, snapshot.task_id, task.id)) return error.SnapshotTaskMismatch;
        if (snapshot.strategy != self.strategy) return error.SnapshotStrategyMismatch;
        return self.runInternal(task, snapshot, null);
    }

    fn runInternal(self: *Self, task: SwarmTask, prior_run: ?*const SwarmSnapshot, shared_budget: ?*TokenBudget) !SwarmRunResult {
        if (self.agents.items.len == 0) return error.NoAgentsRegistered;
        self.cancel_token.reset();

        var blackboard = Blackboard.init(self.allocator);
        defer blackboard.deinit();

        var count_buffer: [32]u8 = undefined;
        const agent_count = std.fmt.bufPrint(&count_buffer, "{d}", .{self.agents.items.len}) catch "0";
        self.emit("swarm.started", .{
            .{ .key = "task", .value = task.id },
            .{ .key = "agents", .value = agent_count },
            .{ .key = "resumed", .value = if (prior_run != null) "true" else "false" },
        });

        var result = SwarmRunResult{};
        errdefer result.deinit(self.allocator);

        // Unlimited runs still account reported usage with a very large limit.
        var local_budget = TokenBudget.init(if (self.token_budget > 0) self.token_budget else std.math.maxInt(u64));
        const budget: *TokenBudget = shared_budget orelse &local_budget;
        const start_tokens = budget.usedTokens();

        var failures: std.ArrayListUnmanaged(AgentFailure) = .empty;
        errdefer {
            for (failures.items) |*failure| failure.deinit(self.allocator);
            failures.deinit(self.allocator);
        }

        const dispatch = switch (self.strategy) {
            .sequential => self.runSequential(task, &blackboard, &failures, &result, prior_run, budget),
            .fan_out => self.runFanOut(task, &blackboard, &failures, &result, prior_run, budget),
            .debate => self.runDebate(task, &blackboard, &failures, &result, prior_run, budget),
            .vote => self.runVote(task, &blackboard, &failures, &result, prior_run, budget),
        };
        dispatch catch |err| {
            if (err == error.SwarmCancelled) {
                self.emit("swarm.cancelled", .{
                    .{ .key = "task", .value = task.id },
                    .{ .key = "error", .value = "SwarmCancelled" },
                });
            }
            return err;
        };

        result.tokens_used = budget.usedTokens() - start_tokens;
        if (budget.exhausted() and (self.token_budget > 0 or shared_budget != null)) result.budget_exhausted = true;
        if (result.budget_exhausted) {
            var used_buffer: [32]u8 = undefined;
            const used_text = std.fmt.bufPrint(&used_buffer, "{d}", .{result.tokens_used}) catch "0";
            var limit_buffer: [32]u8 = undefined;
            const limit_text = std.fmt.bufPrint(&limit_buffer, "{d}", .{budget.limit}) catch "0";
            self.emit("swarm.budget_exhausted", .{
                .{ .key = "task", .value = task.id },
                .{ .key = "used", .value = used_text },
                .{ .key = "limit", .value = limit_text },
            });
        }

        result.failed = try failures.toOwnedSlice(self.allocator);
        result.consensus = try self.aggregate(result.outputs);
        var output_count: [32]u8 = undefined;
        const outputs = std.fmt.bufPrint(&output_count, "{d}", .{result.outputs.len}) catch "0";
        var failed_count_buffer: [32]u8 = undefined;
        const failed_count = std.fmt.bufPrint(&failed_count_buffer, "{d}", .{result.failed.len}) catch "0";
        self.emit("swarm.completed", .{
            .{ .key = "task", .value = task.id },
            .{ .key = "outputs", .value = outputs },
            .{ .key = "failed", .value = failed_count },
        });

        return result;
    }

    fn runSequential(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
        prior_run: ?*const SwarmSnapshot,
        budget: *TokenBudget,
    ) !void {
        var outputs: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs.items) |*output| output.deinit(self.allocator);
            outputs.deinit(self.allocator);
        }

        var previous: ?[]const u8 = null;
        // Sequential outputs form a chain: only a completed prefix can be
        // reused. Once a role is missing (it failed or was never reached), that
        // role and every later role run again so `previous_output` stays
        // consistent with the new outputs.
        var resume_chain = prior_run != null;
        for (self.agents.items) |agent| {
            if (self.cancel_token.isCancelled()) return error.SwarmCancelled;
            if (resume_chain) {
                if (findSnapshotOutput(prior_run.?, agent.role, 0)) |prior| {
                    const content = try self.allocator.dupe(u8, prior.content);
                    errdefer self.allocator.free(content);
                    try outputs.append(self.allocator, .{
                        .role = agent.role,
                        .content = content,
                        .round = prior.round,
                        .attempts = prior.attempts,
                    });
                    previous = content;
                    self.emit("swarm.agent.skipped", .{
                        .{ .key = "role", .value = agent.role },
                        .{ .key = "task", .value = task.id },
                    });
                    continue;
                }
                resume_chain = false;
            }
            if (budget.exhausted()) {
                result.budget_exhausted = true;
                break;
            }
            const outcome = try self.runAgent(agent, task, blackboard, previous, 0, failures, budget) orelse continue;
            errdefer self.allocator.free(outcome.content);
            try outputs.append(self.allocator, .{
                .role = agent.role,
                .content = outcome.content,
                .round = 0,
                .attempts = outcome.attempts,
            });
            previous = outcome.content;
        }

        result.outputs = try outputs.toOwnedSlice(self.allocator);
        result.rounds = 1;
    }

    fn runFanOut(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
        prior_run: ?*const SwarmSnapshot,
        budget: *TokenBudget,
    ) !void {
        if (self.parallel) return self.runFanOutParallel(task, blackboard, failures, result, prior_run, budget);

        var outputs: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs.items) |*output| output.deinit(self.allocator);
            outputs.deinit(self.allocator);
        }

        for (self.agents.items) |agent| {
            if (self.cancel_token.isCancelled()) return error.SwarmCancelled;
            if (prior_run) |snapshot| {
                if (findSnapshotOutput(snapshot, agent.role, 0)) |prior| {
                    const content = try self.allocator.dupe(u8, prior.content);
                    errdefer self.allocator.free(content);
                    try outputs.append(self.allocator, .{
                        .role = agent.role,
                        .content = content,
                        .round = prior.round,
                        .attempts = prior.attempts,
                    });
                    self.emit("swarm.agent.skipped", .{
                        .{ .key = "role", .value = agent.role },
                        .{ .key = "task", .value = task.id },
                    });
                    continue;
                }
            }
            if (budget.exhausted()) {
                result.budget_exhausted = true;
                break;
            }
            const outcome = try self.runAgent(agent, task, blackboard, null, 0, failures, budget) orelse continue;
            errdefer self.allocator.free(outcome.content);
            try outputs.append(self.allocator, .{
                .role = agent.role,
                .content = outcome.content,
                .round = 0,
                .attempts = outcome.attempts,
            });
        }

        result.outputs = try outputs.toOwnedSlice(self.allocator);
        result.rounds = 1;
    }

    /// Fan out on worker threads. Every agent runs independently; outputs and
    /// failures are assembled in registration order, so results are
    /// deterministic regardless of completion order. If a worker thread
    /// cannot be spawned the remaining work runs inline instead of failing the
    /// run. Roles already completed in a resumed snapshot are skipped without
    /// spawning a worker. `max_concurrency` bounds the number of workers:
    /// zero means one thread per runnable agent, one runs inline on the calling
    /// thread and `2..N` uses a pull-based worker pool.
    fn runFanOutParallel(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
        prior_run: ?*const SwarmSnapshot,
        budget: *TokenBudget,
    ) !void {
        const agents = self.agents.items;
        const max_attempts = if (self.max_attempts == 0) 1 else self.max_attempts;

        const jobs = try self.allocator.alloc(ParallelJob, agents.len);
        defer self.allocator.free(jobs);
        defer {
            for (jobs) |*job| {
                if (job.outcome.content) |content| self.allocator.free(content);
            }
        }

        for (agents, 0..) |agent, index| {
            const resumed = if (prior_run) |snapshot| findSnapshotOutput(snapshot, agent.role, 0) else null;
            jobs[index] = .{
                .agent = agent,
                .ctx = .{
                    .allocator = self.allocator,
                    .task = task,
                    .blackboard = blackboard,
                    .previous_output = null,
                    .round = 0,
                    .role = agent.role,
                    .cancel = &self.cancel_token,
                    .budget = budget,
                },
                .budget = budget,
                .max_attempts = max_attempts,
                .skip = resumed != null,
            };
        }

        // Emit lifecycle events up front, in registration order, from the main
        // thread; worker threads never touch the event bus.
        var runnable_list: std.ArrayListUnmanaged(usize) = .empty;
        defer runnable_list.deinit(self.allocator);
        for (agents, 0..) |agent, index| {
            if (jobs[index].skip) {
                self.emit("swarm.agent.skipped", .{
                    .{ .key = "role", .value = agent.role },
                    .{ .key = "task", .value = task.id },
                });
                continue;
            }
            if (self.cancel_token.isCancelled()) return error.SwarmCancelled;
            try runnable_list.append(self.allocator, index);
            self.emit("swarm.agent.started", .{
                .{ .key = "role", .value = agent.role },
                .{ .key = "task", .value = task.id },
            });
        }

        const runnable = runnable_list.items;
        if (runnable.len > 0) {
            if (self.max_concurrency == 1) {
                // A single worker slot runs inline on the calling thread.
                for (runnable) |index| {
                    if (self.cancel_token.isCancelled()) break;
                    ParallelJob.run(&jobs[index]);
                }
            } else if (self.max_concurrency == 0 or self.max_concurrency >= runnable.len) {
                // Unbounded: one thread per runnable agent.
                for (runnable) |index| {
                    const thread = std.Thread.spawn(.{}, ParallelJob.run, .{&jobs[index]}) catch {
                        ParallelJob.run(&jobs[index]);
                        continue;
                    };
                    jobs[index].thread = thread;
                }
                joinJobs(jobs);
            } else {
                const worker_count = self.max_concurrency;
                const threads = try self.allocator.alloc(std.Thread, worker_count);
                defer self.allocator.free(threads);

                var next_index = std.atomic.Value(usize).init(0);
                var spawned: usize = 0;
                for (0..worker_count) |_| {
                    threads[spawned] = std.Thread.spawn(.{}, workerLoop, .{ jobs, runnable, &next_index }) catch {
                        // The main thread takes a worker slot so every runnable
                        // job still executes, then joins spawned workers.
                        workerLoop(jobs, runnable, &next_index);
                        break;
                    };
                    spawned += 1;
                }
                for (threads[0..spawned]) |thread| thread.join();
            }
        }
        if (self.cancel_token.isCancelled()) return error.SwarmCancelled;
        for (jobs) |*job| {
            if (job.outcome.err) |err| {
                if (err == error.AgentCancelled or err == error.SwarmCancelled) return error.SwarmCancelled;
            }
        }

        var outputs: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs.items) |*output| output.deinit(self.allocator);
            outputs.deinit(self.allocator);
        }

        for (jobs, 0..) |*job, index| {
            const agent = agents[index];
            if (job.skip) {
                const prior = if (prior_run) |snapshot| findSnapshotOutput(snapshot, agent.role, 0) else null;
                if (prior) |snapshot_output| {
                    const content = try self.allocator.dupe(u8, snapshot_output.content);
                    errdefer self.allocator.free(content);
                    try outputs.append(self.allocator, .{
                        .role = agent.role,
                        .content = content,
                        .round = snapshot_output.round,
                        .attempts = snapshot_output.attempts,
                    });
                }
                continue;
            }
            if (job.outcome.budget_exhausted) {
                result.budget_exhausted = true;
                self.emit("swarm.agent.skipped", .{
                    .{ .key = "role", .value = agent.role },
                    .{ .key = "task", .value = task.id },
                });
                continue;
            }
            if (job.outcome.content) |content| {
                self.emit("swarm.agent.completed", .{
                    .{ .key = "role", .value = agent.role },
                    .{ .key = "task", .value = task.id },
                });
                try outputs.append(self.allocator, .{
                    .role = agent.role,
                    .content = content,
                    .round = 0,
                    .attempts = job.outcome.attempts,
                });
                job.outcome.content = null;
                continue;
            }

            const agent_error = job.outcome.err orelse error.SwarmAgentFailed;
            self.emit("swarm.agent.failed", .{
                .{ .key = "role", .value = agent.role },
                .{ .key = "task", .value = task.id },
                .{ .key = "error", .value = @errorName(agent_error) },
            });
            if (!self.continue_on_error) return agent_error;

            const role_copy = try self.allocator.dupe(u8, agent.role);
            errdefer self.allocator.free(role_copy);
            const error_copy = try self.allocator.dupe(u8, @errorName(agent_error));
            errdefer self.allocator.free(error_copy);
            try failures.append(self.allocator, .{
                .role = role_copy,
                .error_name = error_copy,
                .attempts = job.outcome.attempts,
            });
        }

        result.outputs = try outputs.toOwnedSlice(self.allocator);
        result.rounds = 1;
    }

    fn runDebate(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
        prior_run: ?*const SwarmSnapshot,
        budget: *TokenBudget,
    ) !void {
        var outputs: std.ArrayListUnmanaged(AgentOutput) = .empty;
        errdefer {
            for (outputs.items) |*output| output.deinit(self.allocator);
            outputs.deinit(self.allocator);
        }

        var previous: ?[]const u8 = null;
        var round: usize = 0;
        if (prior_run) |snapshot| {
            // Carry over the recorded transcript and failure ledger.
            for (snapshot.outputs) |prior| {
                const content = try self.allocator.dupe(u8, prior.content);
                errdefer self.allocator.free(content);
                try outputs.append(self.allocator, .{
                    .role = prior.role,
                    .content = content,
                    .round = prior.round,
                    .attempts = prior.attempts,
                });
            }
            if (outputs.items.len > 0) previous = outputs.items[outputs.items.len - 1].content;
            for (snapshot.failed) |prior| {
                const role_copy = try self.allocator.dupe(u8, prior.role);
                errdefer self.allocator.free(role_copy);
                const error_copy = try self.allocator.dupe(u8, prior.error_name);
                errdefer self.allocator.free(error_copy);
                try failures.append(self.allocator, .{
                    .role = role_copy,
                    .error_name = error_copy,
                    .attempts = prior.attempts,
                });
            }
            round = snapshot.rounds;
        }
        var executed_rounds: usize = round;
        while (round < self.max_rounds) : (round += 1) {
            if (self.cancel_token.isCancelled()) return error.SwarmCancelled;
            if (budget.exhausted()) {
                result.budget_exhausted = true;
                break;
            }
            const round_start = outputs.items.len;
            var stop_for_budget = false;
            for (self.agents.items) |agent| {
                if (self.cancel_token.isCancelled()) return error.SwarmCancelled;
                if (budget.exhausted()) {
                    result.budget_exhausted = true;
                    stop_for_budget = true;
                    break;
                }
                const outcome = try self.runAgent(agent, task, blackboard, previous, round, failures, budget) orelse continue;
                errdefer self.allocator.free(outcome.content);
                try outputs.append(self.allocator, .{
                    .role = agent.role,
                    .content = outcome.content,
                    .round = round,
                    .attempts = outcome.attempts,
                });
                previous = outcome.content;
            }
            if (stop_for_budget) {
                // A partially executed round still counts as recorded so snapshots
                // keep `round < rounds` consistent.
                if (outputs.items.len > round_start) executed_rounds += 1;
                break;
            }
            executed_rounds += 1;

            // A round in which every agent produced the same text has
            // converged; stop early unless the caller disabled it.
            if (self.stop_on_consensus and self.agents.items.len >= 2) {
                const produced = outputs.items[round_start..];
                if (produced.len == self.agents.items.len) {
                    var agreed = true;
                    for (produced[1..]) |output| {
                        if (!std.mem.eql(u8, output.content, produced[0].content)) {
                            agreed = false;
                            break;
                        }
                    }
                    if (agreed) break;
                }
            }
        }

        result.outputs = try outputs.toOwnedSlice(self.allocator);
        result.rounds = executed_rounds;
    }

    fn runVote(
        self: *Self,
        task: SwarmTask,
        blackboard: *Blackboard,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        result: *SwarmRunResult,
        prior_run: ?*const SwarmSnapshot,
        budget: *TokenBudget,
    ) !void {
        try self.runFanOut(task, blackboard, failures, result, prior_run, budget);
        result.rounds = 1;
    }

    /// Run one agent, retrying on failure.
    ///
    /// Returns `null` when the agent failed and the swarm was configured to
    /// continue; the failure is recorded in `failures` with its attempt count.
    /// Cancellation (token set or `error.AgentCancelled`) always aborts with
    /// `error.SwarmCancelled`, regardless of `continue_on_error`.
    fn runAgent(
        self: *Self,
        agent: SwarmAgent,
        task: SwarmTask,
        blackboard: *Blackboard,
        previous_output: ?[]const u8,
        round: usize,
        failures: *std.ArrayListUnmanaged(AgentFailure),
        budget: *TokenBudget,
    ) !?AgentRunOutcome {
        var bounded_previous: ?[]u8 = null;
        defer if (bounded_previous) |buffer| self.allocator.free(buffer);
        const shared_previous: ?[]const u8 = if (previous_output) |previous| blk: {
            if (self.max_shared_output_bytes == 0 or previous.len <= self.max_shared_output_bytes) break :blk previous;
            bounded_previous = try boundedPreviousOutput(self.allocator, previous, self.max_shared_output_bytes);
            break :blk bounded_previous.?;
        } else null;

        const ctx = SwarmContext{
            .allocator = self.allocator,
            .task = task,
            .blackboard = blackboard,
            .previous_output = shared_previous,
            .round = round,
            .role = agent.role,
            .cancel = &self.cancel_token,
            .budget = budget,
        };

        const max_attempts = if (self.max_attempts == 0) 1 else self.max_attempts;
        var attempt: u32 = 0;

        while (attempt < max_attempts) : (attempt += 1) {
            if (self.cancel_token.isCancelled()) return error.SwarmCancelled;
            self.emit("swarm.agent.started", .{
                .{ .key = "role", .value = agent.role },
                .{ .key = "task", .value = task.id },
            });

            const content = agent.run(&ctx) catch |err| {
                self.emit("swarm.agent.failed", .{
                    .{ .key = "role", .value = agent.role },
                    .{ .key = "task", .value = task.id },
                    .{ .key = "error", .value = @errorName(err) },
                });

                // Cancellation aborts the run regardless of continue_on_error.
                if (self.cancel_token.isCancelled() or err == error.AgentCancelled) return error.SwarmCancelled;
                if (!self.continue_on_error) return err;
                if (attempt + 1 < max_attempts) continue;

                const role_copy = try self.allocator.dupe(u8, agent.role);
                errdefer self.allocator.free(role_copy);
                const error_copy = try self.allocator.dupe(u8, @errorName(err));
                errdefer self.allocator.free(error_copy);
                try failures.append(self.allocator, .{
                    .role = role_copy,
                    .error_name = error_copy,
                    .attempts = attempt + 1,
                });
                return null;
            };

            if (self.cancel_token.isCancelled()) {
                self.allocator.free(content);
                self.emit("swarm.agent.failed", .{
                    .{ .key = "role", .value = agent.role },
                    .{ .key = "task", .value = task.id },
                    .{ .key = "error", .value = "SwarmCancelled" },
                });
                return error.SwarmCancelled;
            }

            self.emit("swarm.agent.completed", .{
                .{ .key = "role", .value = agent.role },
                .{ .key = "task", .value = task.id },
            });
            return .{ .content = content, .attempts = attempt + 1 };
        }

        return null;
    }

    fn aggregate(self: *Self, outputs: []const AgentOutput) ![]u8 {
        if (self.aggregator) |aggregator| {
            return aggregator.aggregate(self.allocator, outputs);
        }
        if (self.strategy == .vote) {
            return MajorityVoteAggregator.aggregate(.{}, self.allocator, outputs);
        }
        return ConcatenateAggregator.aggregate(.{}, self.allocator, outputs);
    }

    /// Publish a small JSON payload on the event bus.
    ///
    /// `pairs` is a tuple of `EventPair` entries; keys and values are encoded
    /// as JSON strings through `std.json.fmt`. Publication and logging are
    /// observer-style: failures are counted in `dropped_events` and set
    /// `degraded`, they never fail the run (RULES §2.2).
    fn emit(self: *Self, topic: []const u8, pairs: anytype) void {
        if (self.event_bus) |bus| {
            self.publishEvent(bus, topic, pairs) catch {
                self.degraded = true;
                self.dropped_events += 1;
            };
        }
        if (self.logger) |logger| {
            logger.child("swarm").info(topic, &.{});
        }
    }

    fn publishEvent(self: *Self, bus: runtime.EventBus, topic: []const u8, pairs: anytype) !void {
        var buffer: std.ArrayListUnmanaged(u8) = .empty;
        defer buffer.deinit(self.allocator);

        try buffer.append(self.allocator, '{');
        inline for (pairs, 0..) |pair, index| {
            if (index > 0) try buffer.append(self.allocator, ',');
            try buffer.print(self.allocator, "{f}:{f}", .{
                std.json.fmt(pair.key, .{}),
                std.json.fmt(pair.value, .{}),
            });
        }
        try buffer.append(self.allocator, '}');

        _ = try bus.publish(topic, buffer.items);
    }
};

/// Keep the tail of `previous` (UTF-8 safe) with a leading omission marker.
fn boundedPreviousOutput(allocator: std.mem.Allocator, previous: []const u8, max_bytes: usize) std.mem.Allocator.Error![]u8 {
    var start = previous.len - max_bytes;
    while (start < previous.len and (previous[start] & 0xC0) == 0x80) start += 1;
    return std.fmt.allocPrint(allocator, "[...{d} bytes omitted...]\n{s}", .{ start, previous[start..] });
}

/// Find the first recorded output for `role` in `round`.
fn findSnapshotOutput(snapshot: *const SwarmSnapshot, role: []const u8, round: usize) ?*const AgentOutput {
    for (snapshot.outputs) |*output| {
        if (output.round == round and std.mem.eql(u8, output.role, role)) return output;
    }
    return null;
}

/// Pull-based worker loop for the bounded fan-out pool. Workers claim job
/// indices through `next_index` until every runnable job was executed.
fn workerLoop(jobs: []ParallelJob, runnable: []const usize, next_index: *std.atomic.Value(usize)) void {
    while (true) {
        const slot = next_index.fetchAdd(1, .acq_rel);
        if (slot >= runnable.len) return;
        ParallelJob.run(&jobs[runnable[slot]]);
    }
}

/// Join every spawned worker exactly once.
fn joinJobs(jobs: []ParallelJob) void {
    for (jobs) |*job| {
        if (job.thread) |thread| {
            thread.join();
            job.thread = null;
        }
    }
}

// ── Tests ────────────────────────────────────────────────────────────────────

const TestAgent = struct {
    role: []const u8,
    reply: []const u8,
    seen_previous: bool = false,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *TestAgent = @ptrCast(@alignCast(ptr));
        self.seen_previous = ctx.previous_output != null;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *TestAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm fan out collects one output per agent" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();

    var planner = TestAgent{ .role = "planner", .reply = "plan" };
    var critic = TestAgent{ .role = "critic", .reply = "critique" };
    try swarm.register(planner.agent());
    try swarm.register(critic.agent());

    var result = try swarm.run(.{ .id = "t1", .instruction = "do it" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("plan", result.outputs[0].content);
    try std.testing.expectEqualStrings("critique", result.outputs[1].content);
    try std.testing.expect(result.consensus != null);
}

test "swarm rejects duplicate roles" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();

    var agent = TestAgent{ .role = "planner", .reply = "plan" };
    try swarm.register(agent.agent());
    try std.testing.expectError(error.DuplicateAgentRole, swarm.register(agent.agent()));
}

test "swarm sequential strategy chains outputs" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();
    swarm.strategy = .sequential;

    var first = TestAgent{ .role = "first", .reply = "one" };
    var second = TestAgent{ .role = "second", .reply = "two" };
    try swarm.register(first.agent());
    try swarm.register(second.agent());

    var result = try swarm.run(.{ .id = "t2", .instruction = "chain" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(second.seen_previous);
    try std.testing.expect(!first.seen_previous);
}

test "swarm debate runs multiple rounds" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();
    swarm.strategy = .debate;
    swarm.max_rounds = 2;

    var agent = TestAgent{ .role = "only", .reply = "reply" };
    try swarm.register(agent.agent());

    var result = try swarm.run(.{ .id = "t3", .instruction = "debate" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.rounds);
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
}

test "swarm vote picks the majority output" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();
    swarm.strategy = .vote;

    var a = TestAgent{ .role = "a", .reply = "same" };
    var b = TestAgent{ .role = "b", .reply = "same" };
    var c = TestAgent{ .role = "c", .reply = "other" };
    try swarm.register(a.agent());
    try swarm.register(b.agent());
    try swarm.register(c.agent());

    var result = try swarm.run(.{ .id = "t4", .instruction = "vote" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("same", result.consensus.?);
}

test "swarm blackboard is shared between agents" {
    var swarm = Swarm.init(std.testing.allocator);
    defer swarm.deinit();

    var agent = TestAgent{ .role = "writer", .reply = "ok" };
    try swarm.register(agent.agent());

    // The context exposes the blackboard; the agent may write to it.
    var result = try swarm.run(.{ .id = "t5", .instruction = "blackboard" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
}

const FlakyAgent = struct {
    role: []const u8,
    failures_before_success: usize = 0,
    calls: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *FlakyAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.calls <= self.failures_before_success) return error.AgentUnavailable;
        return ctx.allocator.dupe(u8, "recovered");
    }

    fn agent(self: *FlakyAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm isolates a failing agent" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();

    var broken = FlakyAgent{ .role = "broken", .failures_before_success = 1 };
    var healthy = FlakyAgent{ .role = "healthy" };
    try swarm_inst.register(broken.agent());
    try swarm_inst.register(healthy.agent());

    var result = try swarm_inst.run(.{ .id = "t6", .instruction = "isolate" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("healthy", result.outputs[0].role);
    try std.testing.expectEqual(@as(usize, 1), result.failed.len);
    try std.testing.expectEqualStrings("broken", result.failed[0].role);
    try std.testing.expectEqualStrings("AgentUnavailable", result.failed[0].error_name);
}

test "swarm retries a failing agent" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.max_attempts = 3;

    var flaky = FlakyAgent{ .role = "flaky", .failures_before_success = 2 };
    try swarm_inst.register(flaky.agent());

    var result = try swarm_inst.run(.{ .id = "t7", .instruction = "retry" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), flaky.calls);
    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("recovered", result.outputs[0].content);
    try std.testing.expectEqual(@as(u32, 3), result.outputs[0].attempts);
    try std.testing.expectEqual(@as(usize, 0), result.failed.len);
}

test "swarm can abort when an agent fails" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.continue_on_error = false;

    var broken = FlakyAgent{ .role = "broken", .failures_before_success = 1 };
    try swarm_inst.register(broken.agent());

    try std.testing.expectError(error.AgentUnavailable, swarm_inst.run(.{ .id = "t8", .instruction = "abort" }));
}

test "blackboard owns and releases its values" {
    var blackboard = Blackboard.init(std.testing.allocator);
    defer blackboard.deinit();

    try blackboard.put("key", "value");
    try std.testing.expectEqualStrings("value", blackboard.get("key").?);
    try std.testing.expectEqual(@as(usize, 1), blackboard.count());

    try blackboard.put("key", "other");
    try std.testing.expectEqualStrings("other", blackboard.get("key").?);
}

test "blackboard owns copies of keys and supports removal" {
    var blackboard = Blackboard.init(std.testing.allocator);
    defer blackboard.deinit();

    var key_buffer = [_]u8{ 'k', 'e', 'y' };
    var value_buffer = [_]u8{ 'v', 'a', 'l' };
    try blackboard.put(&key_buffer, &value_buffer);
    // Mutating the caller's buffers must not affect the stored entry.
    key_buffer[0] = 'X';
    value_buffer[0] = 'X';
    try std.testing.expectEqualStrings("val", blackboard.get("key").?);
    try std.testing.expect(blackboard.get("Xey") == null);

    try std.testing.expect(blackboard.remove("key"));
    try std.testing.expect(!blackboard.remove("key"));
    try std.testing.expectEqual(@as(usize, 0), blackboard.count());
}

test "swarm vote breaks ties by registration order" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .vote;

    var a = TestAgent{ .role = "a", .reply = "first" };
    var b = TestAgent{ .role = "b", .reply = "second" };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());

    var result = try swarm_inst.run(.{ .id = "t_tie", .instruction = "vote" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("first", result.consensus.?);
}

test "swarm debate stops early when agents converge" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .debate;
    swarm_inst.max_rounds = 3;

    var a = TestAgent{ .role = "a", .reply = "agreed" };
    var b = TestAgent{ .role = "b", .reply = "agreed" };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());

    var result = try swarm_inst.run(.{ .id = "t_conv", .instruction = "debate" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), result.rounds);
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);

    // Disagreeing agents keep debating until max_rounds.
    var split = Swarm.init(std.testing.allocator);
    defer split.deinit();
    split.strategy = .debate;
    split.max_rounds = 2;
    var x = TestAgent{ .role = "x", .reply = "x" };
    var y = TestAgent{ .role = "y", .reply = "y" };
    try split.register(x.agent());
    try split.register(y.agent());

    var split_result = try split.run(.{ .id = "t_split", .instruction = "debate" });
    defer split_result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), split_result.rounds);
    try std.testing.expectEqual(@as(usize, 4), split_result.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), split_result.outputs[2].round);
}

const DebateProbe = struct {
    role: []const u8,
    reply: []const u8,
    calls: usize = 0,
    second_round_previous: ?[]const u8 = null,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *DebateProbe = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.calls == 2) self.second_round_previous = ctx.previous_output;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *DebateProbe) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm debate carries the previous output into the next round" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .debate;
    swarm_inst.max_rounds = 2;

    var first = DebateProbe{ .role = "first", .reply = "one" };
    var second = DebateProbe{ .role = "second", .reply = "two" };
    try swarm_inst.register(first.agent());
    try swarm_inst.register(second.agent());

    var result = try swarm_inst.run(.{ .id = "t_carry", .instruction = "debate" });
    defer result.deinit(std.testing.allocator);

    // The first agent of round 1 starts from round 0's last output.
    try std.testing.expect(first.second_round_previous != null);
    try std.testing.expectEqualStrings("two", first.second_round_previous.?);
    try std.testing.expect(second.second_round_previous != null);
    try std.testing.expectEqualStrings("one", second.second_round_previous.?);
    try std.testing.expectEqual(@as(usize, 2), result.rounds);
}

const ParallelProbe = struct {
    const Shared = struct {
        started: std.atomic.Value(usize),
        overlapped: std.atomic.Value(usize),
    };

    role: []const u8,
    shared: *Shared,
    reply: []const u8,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *ParallelProbe = @ptrCast(@alignCast(ptr));
        _ = self.shared.started.fetchAdd(1, .acq_rel);
        var spins: usize = 0;
        while (self.shared.started.load(.acquire) < 2 and spins < 100_000_000) : (spins += 1) {
            std.atomic.spinLoopHint();
        }
        if (self.shared.started.load(.acquire) >= 2) {
            _ = self.shared.overlapped.fetchAdd(1, .acq_rel);
        }
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *ParallelProbe) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm parallel fan out runs agents concurrently and keeps registration order" {
    var shared = ParallelProbe.Shared{
        .started = std.atomic.Value(usize).init(0),
        .overlapped = std.atomic.Value(usize).init(0),
    };
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;
    swarm_inst.parallel = true;

    var a = ParallelProbe{ .role = "a", .shared = &shared, .reply = "one" };
    var b = ParallelProbe{ .role = "b", .shared = &shared, .reply = "two" };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());

    var result = try swarm_inst.run(.{ .id = "t_parallel", .instruction = "parallel" });
    defer result.deinit(std.testing.allocator);

    // Both agents were running at the same time (each saw the other start).
    try std.testing.expectEqual(@as(usize, 2), shared.overlapped.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("a", result.outputs[0].role);
    try std.testing.expectEqualStrings("one", result.outputs[0].content);
    try std.testing.expectEqualStrings("b", result.outputs[1].role);
    try std.testing.expectEqualStrings("two", result.outputs[1].content);
}

test "swarm parallel fan out isolates failures and records attempts" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;
    swarm_inst.parallel = true;
    swarm_inst.max_attempts = 2;

    var first = TestAgent{ .role = "first", .reply = "one" };
    var bad = FlakyAgent{ .role = "bad", .failures_before_success = 5 };
    var last = TestAgent{ .role = "last", .reply = "three" };
    try swarm_inst.register(first.agent());
    try swarm_inst.register(bad.agent());
    try swarm_inst.register(last.agent());

    var result = try swarm_inst.run(.{ .id = "t_parallel_fail", .instruction = "isolate" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("first", result.outputs[0].role);
    try std.testing.expectEqualStrings("last", result.outputs[1].role);
    try std.testing.expectEqual(@as(usize, 1), result.failed.len);
    try std.testing.expectEqualStrings("bad", result.failed[0].role);
    try std.testing.expectEqualStrings("AgentUnavailable", result.failed[0].error_name);
    try std.testing.expectEqual(@as(u32, 2), result.failed[0].attempts);
    try std.testing.expectEqual(@as(usize, 2), bad.calls);

    // With continue_on_error = false a parallel failure aborts the run and all
    // worker outputs are released.
    var aborting = Swarm.init(std.testing.allocator);
    defer aborting.deinit();
    aborting.strategy = .fan_out;
    aborting.parallel = true;
    aborting.continue_on_error = false;
    var broken = FlakyAgent{ .role = "broken", .failures_before_success = 1 };
    var ok_agent = TestAgent{ .role = "ok", .reply = "ok" };
    try aborting.register(broken.agent());
    try aborting.register(ok_agent.agent());
    try std.testing.expectError(error.AgentUnavailable, aborting.run(.{ .id = "t_parallel_abort", .instruction = "abort" }));
}

test "swarm publishes parseable json events" {
    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();

    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.event_bus = app_context.eventBus();

    var agent = TestAgent{ .role = "only", .reply = "ok" };
    try swarm_inst.register(agent.agent());

    var result = try swarm_inst.run(.{ .id = "t_events", .instruction = "events" });
    defer result.deinit(std.testing.allocator);

    const events = try app_context.eventBus().snapshot(std.testing.allocator);
    defer {
        for (events) |*event| event.deinit(std.testing.allocator);
        std.testing.allocator.free(events);
    }
    try std.testing.expectEqual(@as(usize, 4), events.len);
    try std.testing.expectEqualStrings("swarm.started", events[0].topic);
    try std.testing.expectEqualStrings("swarm.agent.started", events[1].topic);
    try std.testing.expectEqualStrings("swarm.agent.completed", events[2].topic);
    try std.testing.expectEqualStrings("swarm.completed", events[3].topic);
    for (events) |event| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, event.payload_json, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
        try std.testing.expect(parsed.value.object.get("task") != null);
    }
    try std.testing.expect(!swarm_inst.degraded);
    try std.testing.expectEqual(@as(usize, 0), swarm_inst.dropped_events);
}

const FailingEventBus = struct {
    const vtable = runtime.EventBus.VTable{
        .publish = publish,
        .snapshot = snapshot,
        .poll_after = pollAfter,
        .latest_seq = latestSeq,
        .subscribe = subscribe,
        .unsubscribe = unsubscribe,
        .poll_subscription = pollSubscription,
        .subscription_count = subscriptionCount,
    };

    fn publish(_: *anyopaque, _: []const u8, _: []const u8) anyerror!u64 {
        return error.BusUnavailable;
    }
    fn snapshot(_: *anyopaque, _: std.mem.Allocator) anyerror![]runtime.RuntimeEvent {
        unreachable;
    }
    fn pollAfter(_: *anyopaque, _: std.mem.Allocator, _: u64) anyerror![]runtime.RuntimeEvent {
        unreachable;
    }
    fn latestSeq(_: *anyopaque) u64 {
        return 0;
    }
    fn subscribe(_: *anyopaque, _: []const []const u8, _: u64) anyerror!u64 {
        unreachable;
    }
    fn unsubscribe(_: *anyopaque, _: u64) anyerror!void {
        unreachable;
    }
    fn pollSubscription(_: *anyopaque, _: std.mem.Allocator, _: u64, _: usize) anyerror!runtime.EventBatch {
        unreachable;
    }
    fn subscriptionCount(_: *anyopaque) usize {
        return 0;
    }
};

test "swarm swallows event bus failures and records degraded" {
    var dummy: u8 = 0;
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.event_bus = .{ .ptr = @ptrCast(&dummy), .vtable = &FailingEventBus.vtable };

    var agent = TestAgent{ .role = "only", .reply = "ok" };
    try swarm_inst.register(agent.agent());

    var result = try swarm_inst.run(.{ .id = "t_degraded", .instruction = "still runs" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("ok", result.outputs[0].content);
    try std.testing.expect(swarm_inst.degraded);
    try std.testing.expect(swarm_inst.dropped_events >= 3);
}

const ChainAgent = struct {
    role: []const u8,
    reply: []const u8,
    failures_before_success: usize = 0,
    calls: usize = 0,
    seen_previous: bool = false,
    last_previous: ?[]const u8 = null,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *ChainAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.seen_previous = ctx.previous_output != null;
        self.last_previous = ctx.previous_output;
        if (self.calls <= self.failures_before_success) return error.AgentUnavailable;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *ChainAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm snapshot round trips through json" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;

    var ok = ChainAgent{ .role = "planner", .reply = "line \"quoted\"\nnext" };
    var bad = ChainAgent{ .role = "critic", .reply = "unused", .failures_before_success = 5 };
    try swarm_inst.register(ok.agent());
    try swarm_inst.register(bad.agent());

    var result = try swarm_inst.run(.{ .id = "snap_1", .instruction = "capture" });
    defer result.deinit(std.testing.allocator);

    var snapshot = try SwarmSnapshot.fromResult(std.testing.allocator, "snap_1", swarm_inst.strategy, &result);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("snap_1", snapshot.task_id);
    try std.testing.expectEqual(SwarmStrategy.fan_out, snapshot.strategy);
    try std.testing.expectEqual(@as(usize, 1), snapshot.rounds);
    try std.testing.expectEqual(@as(usize, 1), snapshot.outputs.len);
    try std.testing.expectEqualStrings("planner", snapshot.outputs[0].role);
    try std.testing.expectEqualStrings("line \"quoted\"\nnext", snapshot.outputs[0].content);
    try std.testing.expectEqual(@as(u32, 1), snapshot.outputs[0].attempts);
    try std.testing.expectEqual(@as(usize, 1), snapshot.failed.len);
    try std.testing.expectEqualStrings("critic", snapshot.failed[0].role);
    try std.testing.expectEqualStrings("AgentUnavailable", snapshot.failed[0].error_name);

    const json = try snapshot.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);

    var restored = try SwarmSnapshot.fromJson(std.testing.allocator, json);
    defer restored.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("snap_1", restored.task_id);
    try std.testing.expectEqual(SwarmStrategy.fan_out, restored.strategy);
    try std.testing.expectEqual(@as(usize, 1), restored.rounds);
    try std.testing.expectEqual(@as(usize, 1), restored.outputs.len);
    try std.testing.expectEqualStrings("planner", restored.outputs[0].role);
    try std.testing.expectEqualStrings("line \"quoted\"\nnext", restored.outputs[0].content);
    try std.testing.expectEqual(@as(usize, 0), restored.outputs[0].round);
    try std.testing.expectEqual(@as(u32, 1), restored.outputs[0].attempts);
    try std.testing.expectEqual(@as(usize, 1), restored.failed.len);
    try std.testing.expectEqualStrings("critic", restored.failed[0].role);
    try std.testing.expectEqualStrings("AgentUnavailable", restored.failed[0].error_name);

    // Invalid documents are rejected without leaking.
    try std.testing.expectError(error.InvalidSnapshot, SwarmSnapshot.fromJson(std.testing.allocator, "not json"));
    try std.testing.expectError(error.InvalidSnapshot, SwarmSnapshot.fromJson(std.testing.allocator, "{\"task_id\":\"x\",\"strategy\":\"unknown\",\"rounds\":0,\"outputs\":[],\"failed\":[]}"));
    try std.testing.expectError(error.InvalidSnapshot, SwarmSnapshot.fromJson(std.testing.allocator, "{\"task_id\":\"x\",\"strategy\":\"sequential\",\"rounds\":0,\"outputs\":[{\"role\":\"a\",\"content\":\"c\",\"round\":0,\"attempts\":0}],\"failed\":[]}"));
    try std.testing.expectError(error.InvalidSnapshot, SwarmSnapshot.fromJson(std.testing.allocator, "{\"task_id\":\"x\",\"strategy\":\"sequential\",\"rounds\":-1,\"outputs\":[],\"failed\":[]}"));
    // A valid entry before a malformed one must release the earlier copy.
    try std.testing.expectError(error.InvalidSnapshot, SwarmSnapshot.fromJson(std.testing.allocator, "{\"task_id\":\"x\",\"strategy\":\"sequential\",\"rounds\":1,\"outputs\":[{\"role\":\"a\",\"content\":\"c\",\"round\":0,\"attempts\":1},{\"role\":\"b\"}],\"failed\":[]}"));
    // Outputs must fit inside the recorded round count.
    try std.testing.expectError(error.InvalidSnapshot, SwarmSnapshot.fromJson(std.testing.allocator, "{\"task_id\":\"x\",\"strategy\":\"debate\",\"rounds\":0,\"outputs\":[{\"role\":\"a\",\"content\":\"c\",\"round\":0,\"attempts\":1}],\"failed\":[]}"));
    try std.testing.expectError(error.InvalidSnapshot, SwarmSnapshot.fromJson(std.testing.allocator, "{\"task_id\":\"x\",\"strategy\":\"debate\",\"rounds\":1,\"outputs\":[{\"role\":\"a\",\"content\":\"c\",\"round\":1,\"attempts\":1}],\"failed\":[]}"));
}

test "swarm resume skips completed sequential agents and feeds previous output" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;

    var first = ChainAgent{ .role = "first", .reply = "one" };
    var second = ChainAgent{ .role = "second", .reply = "two", .failures_before_success = 1 };
    try swarm_inst.register(first.agent());
    try swarm_inst.register(second.agent());

    var first_result = try swarm_inst.run(.{ .id = "resume_seq", .instruction = "chain" });
    defer first_result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), first_result.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), first_result.failed.len);
    try std.testing.expectEqual(@as(usize, 1), first.calls);
    try std.testing.expectEqual(@as(usize, 1), second.calls);

    var snapshot = try SwarmSnapshot.fromResult(std.testing.allocator, "resume_seq", swarm_inst.strategy, &first_result);
    defer snapshot.deinit(std.testing.allocator);

    var resumed = try swarm_inst.runResuming(.{ .id = "resume_seq", .instruction = "chain" }, &snapshot);
    defer resumed.deinit(std.testing.allocator);

    // The completed first role was not called again; the failed second role
    // was retried and received the resumed output as previous_output.
    try std.testing.expectEqual(@as(usize, 1), first.calls);
    try std.testing.expectEqual(@as(usize, 2), second.calls);
    try std.testing.expect(second.seen_previous);
    try std.testing.expectEqualStrings("one", second.last_previous.?);
    try std.testing.expectEqual(@as(usize, 2), resumed.outputs.len);
    try std.testing.expectEqualStrings("first", resumed.outputs[0].role);
    try std.testing.expectEqualStrings("one", resumed.outputs[0].content);
    try std.testing.expectEqualStrings("second", resumed.outputs[1].role);
    try std.testing.expectEqualStrings("two", resumed.outputs[1].content);
    try std.testing.expectEqual(@as(usize, 0), resumed.failed.len);
}

test "swarm resume retries only missing roles and validates task and strategy" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;

    var good = ChainAgent{ .role = "good", .reply = "good output" };
    var bad = ChainAgent{ .role = "bad", .reply = "bad output", .failures_before_success = 1 };
    try swarm_inst.register(good.agent());
    try swarm_inst.register(bad.agent());

    var first = try swarm_inst.run(.{ .id = "resume_fan", .instruction = "fan" });
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), first.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), first.failed.len);

    var snapshot = try SwarmSnapshot.fromResult(std.testing.allocator, "resume_fan", swarm_inst.strategy, &first);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectError(error.SnapshotTaskMismatch, swarm_inst.runResuming(.{ .id = "other", .instruction = "fan" }, &snapshot));

    swarm_inst.strategy = .vote;
    try std.testing.expectError(error.SnapshotStrategyMismatch, swarm_inst.runResuming(.{ .id = "resume_fan", .instruction = "fan" }, &snapshot));
    swarm_inst.strategy = .fan_out;

    var resumed = try swarm_inst.runResuming(.{ .id = "resume_fan", .instruction = "fan" }, &snapshot);
    defer resumed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), good.calls);
    try std.testing.expectEqual(@as(usize, 2), bad.calls);
    try std.testing.expectEqual(@as(usize, 2), resumed.outputs.len);
    try std.testing.expectEqualStrings("good", resumed.outputs[0].role);
    try std.testing.expectEqualStrings("good output", resumed.outputs[0].content);
    try std.testing.expectEqual(@as(u32, 1), resumed.outputs[0].attempts);
    try std.testing.expectEqualStrings("bad", resumed.outputs[1].role);
    try std.testing.expectEqualStrings("bad output", resumed.outputs[1].content);
    try std.testing.expectEqual(@as(u32, 1), resumed.outputs[1].attempts);
    try std.testing.expectEqual(@as(usize, 0), resumed.failed.len);
    try std.testing.expectEqualStrings("good output\n---\nbad output", resumed.consensus.?);
}

test "swarm parallel resume skips completed roles in order and emits skipped events" {
    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();

    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;
    swarm_inst.parallel = true;
    swarm_inst.event_bus = app_context.eventBus();

    var first = ChainAgent{ .role = "first", .reply = "one" };
    var second = ChainAgent{ .role = "second", .reply = "two", .failures_before_success = 1 };
    var third = ChainAgent{ .role = "third", .reply = "three" };
    try swarm_inst.register(first.agent());
    try swarm_inst.register(second.agent());
    try swarm_inst.register(third.agent());

    var initial = try swarm_inst.run(.{ .id = "resume_par", .instruction = "parallel" });
    defer initial.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), initial.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), initial.failed.len);

    var snapshot = try SwarmSnapshot.fromResult(std.testing.allocator, "resume_par", swarm_inst.strategy, &initial);
    defer snapshot.deinit(std.testing.allocator);

    var resumed = try swarm_inst.runResuming(.{ .id = "resume_par", .instruction = "parallel" }, &snapshot);
    defer resumed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), first.calls);
    try std.testing.expectEqual(@as(usize, 2), second.calls);
    try std.testing.expectEqual(@as(usize, 1), third.calls);
    try std.testing.expectEqual(@as(usize, 3), resumed.outputs.len);
    try std.testing.expectEqualStrings("first", resumed.outputs[0].role);
    try std.testing.expectEqualStrings("one", resumed.outputs[0].content);
    try std.testing.expectEqualStrings("second", resumed.outputs[1].role);
    try std.testing.expectEqualStrings("two", resumed.outputs[1].content);
    try std.testing.expectEqualStrings("third", resumed.outputs[2].role);
    try std.testing.expectEqualStrings("three", resumed.outputs[2].content);
    try std.testing.expectEqual(@as(usize, 0), resumed.failed.len);

    const events = try app_context.eventBus().snapshot(std.testing.allocator);
    defer {
        for (events) |*event| event.deinit(std.testing.allocator);
        std.testing.allocator.free(events);
    }
    // Initial run: started, 3x agent.started, 2x agent.completed, agent.failed, completed.
    const resumed_events = events[8..];
    try std.testing.expectEqual(@as(usize, 6), resumed_events.len);
    try std.testing.expectEqualStrings("swarm.started", resumed_events[0].topic);
    try std.testing.expectEqualStrings("swarm.agent.skipped", resumed_events[1].topic);
    try std.testing.expectEqualStrings("swarm.agent.started", resumed_events[2].topic);
    try std.testing.expectEqualStrings("swarm.agent.skipped", resumed_events[3].topic);
    try std.testing.expectEqualStrings("swarm.agent.completed", resumed_events[4].topic);
    try std.testing.expectEqualStrings("swarm.completed", resumed_events[5].topic);
    try std.testing.expect(std.mem.find(u8, resumed_events[0].payload_json, "\"resumed\":\"true\"") != null);
    try std.testing.expect(std.mem.find(u8, resumed_events[1].payload_json, "\"role\":\"first\"") != null);
}

test "swarm resume continues debate from recorded rounds" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .debate;
    swarm_inst.max_rounds = 1;

    var a = ChainAgent{ .role = "a", .reply = "alpha" };
    var b = ChainAgent{ .role = "b", .reply = "beta" };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());

    var first = try swarm_inst.run(.{ .id = "resume_debate", .instruction = "debate" });
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), first.rounds);
    try std.testing.expectEqual(@as(usize, 2), first.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), a.calls);
    try std.testing.expectEqual(@as(usize, 1), b.calls);

    var snapshot = try SwarmSnapshot.fromResult(std.testing.allocator, "resume_debate", swarm_inst.strategy, &first);
    defer snapshot.deinit(std.testing.allocator);

    // With the same max_rounds no agent runs again; the transcript is returned.
    var unchanged = try swarm_inst.runResuming(.{ .id = "resume_debate", .instruction = "debate" }, &snapshot);
    defer unchanged.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), unchanged.rounds);
    try std.testing.expectEqual(@as(usize, 2), unchanged.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), a.calls);
    try std.testing.expectEqual(@as(usize, 1), b.calls);

    // Raising max_rounds continues with one more round from the last output.
    swarm_inst.max_rounds = 2;
    var extended = try swarm_inst.runResuming(.{ .id = "resume_debate", .instruction = "debate" }, &snapshot);
    defer extended.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), extended.rounds);
    try std.testing.expectEqual(@as(usize, 4), extended.outputs.len);
    try std.testing.expectEqual(@as(usize, 2), a.calls);
    try std.testing.expectEqual(@as(usize, 2), b.calls);
    try std.testing.expectEqualStrings("beta", a.last_previous.?);
    try std.testing.expectEqualStrings("alpha", b.last_previous.?);
    try std.testing.expectEqualStrings("alpha", extended.outputs[0].content);
    try std.testing.expectEqualStrings("beta", extended.outputs[1].content);
    try std.testing.expectEqualStrings("alpha", extended.outputs[2].content);
    try std.testing.expectEqual(@as(usize, 1), extended.outputs[2].round);
    try std.testing.expectEqualStrings("beta", extended.outputs[3].content);
    try std.testing.expectEqual(@as(usize, 1), extended.outputs[3].round);
}

test "swarm sequential resume reruns roles after a broken chain" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;

    var first = ChainAgent{ .role = "first", .reply = "one" };
    var middle = ChainAgent{ .role = "middle", .reply = "middle", .failures_before_success = 1 };
    var last = ChainAgent{ .role = "last", .reply = "last" };
    try swarm_inst.register(first.agent());
    try swarm_inst.register(middle.agent());
    try swarm_inst.register(last.agent());

    var initial = try swarm_inst.run(.{ .id = "resume_chain", .instruction = "chain" });
    defer initial.deinit(std.testing.allocator);
    // first and last succeeded; middle failed and chained output is stale.
    try std.testing.expectEqual(@as(usize, 2), initial.outputs.len);
    try std.testing.expectEqualStrings("first", initial.outputs[0].role);
    try std.testing.expectEqualStrings("last", initial.outputs[1].role);
    try std.testing.expectEqual(@as(usize, 1), initial.failed.len);

    var snapshot = try SwarmSnapshot.fromResult(std.testing.allocator, "resume_chain", swarm_inst.strategy, &initial);
    defer snapshot.deinit(std.testing.allocator);

    var resumed = try swarm_inst.runResuming(.{ .id = "resume_chain", .instruction = "chain" }, &snapshot);
    defer resumed.deinit(std.testing.allocator);

    // Only the intact prefix (first) is skipped; middle and the downstream
    // last re-run with consistent previous outputs.
    try std.testing.expectEqual(@as(usize, 1), first.calls);
    try std.testing.expectEqual(@as(usize, 2), middle.calls);
    try std.testing.expectEqual(@as(usize, 2), last.calls);
    try std.testing.expectEqual(@as(usize, 3), resumed.outputs.len);
    try std.testing.expectEqualStrings("one", middle.last_previous.?);
    try std.testing.expectEqualStrings("middle", last.last_previous.?);
    try std.testing.expectEqualStrings("one", resumed.outputs[0].content);
    try std.testing.expectEqualStrings("middle", resumed.outputs[1].content);
    try std.testing.expectEqualStrings("last", resumed.outputs[2].content);
    try std.testing.expectEqual(@as(usize, 0), resumed.failed.len);
}

test "swarm resume ignores outputs for unregistered roles" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;

    var only = ChainAgent{ .role = "only", .reply = "fresh" };
    try swarm_inst.register(only.agent());

    var snapshot = try SwarmSnapshot.fromJson(std.testing.allocator, "{\"task_id\":\"resume_ghost\",\"strategy\":\"fan_out\",\"rounds\":1,\"outputs\":[{\"role\":\"ghost\",\"content\":\"boo\",\"round\":0,\"attempts\":1}],\"failed\":[{\"role\":\"ghost\",\"error_name\":\"AgentUnavailable\",\"attempts\":2}]}");
    defer snapshot.deinit(std.testing.allocator);

    var resumed = try swarm_inst.runResuming(.{ .id = "resume_ghost", .instruction = "fan" }, &snapshot);
    defer resumed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), only.calls);
    try std.testing.expectEqual(@as(usize, 1), resumed.outputs.len);
    try std.testing.expectEqualStrings("only", resumed.outputs[0].role);
    try std.testing.expectEqualStrings("fresh", resumed.outputs[0].content);
    try std.testing.expectEqual(@as(usize, 0), resumed.failed.len);
}

const CancellingAgent = struct {
    swarm: *Swarm,
    role: []const u8,
    reply: []const u8,
    calls: usize = 0,
    observed_cancel: bool = false,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *CancellingAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.swarm.cancel();
        self.observed_cancel = ctx.isCancelled();
        if (self.observed_cancel) return error.AgentCancelled;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *CancellingAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

const CooperativeAgent = struct {
    role: []const u8,
    reply: []const u8,
    calls: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *CooperativeAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (ctx.isCancelled()) return error.AgentCancelled;
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *CooperativeAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm cancellation aborts the run and resets for the next run" {
    var app_context = try runtime.AppContext.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.*.io(), .{
        .console_log_enabled = false,
    });
    defer app_context.deinit();

    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;
    swarm_inst.event_bus = app_context.eventBus();

    var canceller = CancellingAgent{ .swarm = &swarm_inst, .role = "canceller", .reply = "never" };
    var follower = ChainAgent{ .role = "follower", .reply = "after" };
    try swarm_inst.register(canceller.agent());
    try swarm_inst.register(follower.agent());

    // continue_on_error defaults to true, yet cancellation still aborts and the
    // second agent never runs.
    try std.testing.expectError(error.SwarmCancelled, swarm_inst.run(.{ .id = "cancel_1", .instruction = "stop" }));
    try std.testing.expectEqual(@as(usize, 1), canceller.calls);
    try std.testing.expect(canceller.observed_cancel);
    try std.testing.expectEqual(@as(usize, 0), follower.calls);

    const events = try app_context.eventBus().snapshot(std.testing.allocator);
    defer {
        for (events) |*event| event.deinit(std.testing.allocator);
        std.testing.allocator.free(events);
    }
    try std.testing.expectEqual(@as(usize, 4), events.len);
    try std.testing.expectEqualStrings("swarm.started", events[0].topic);
    try std.testing.expectEqualStrings("swarm.agent.started", events[1].topic);
    try std.testing.expectEqualStrings("swarm.agent.failed", events[2].topic);
    try std.testing.expectEqualStrings("swarm.cancelled", events[3].topic);
    for (events) |event| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, event.payload_json, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
    }

    // A stale cancel flag does not block the next run: every run starts fresh.
    var fresh = Swarm.init(std.testing.allocator);
    defer fresh.deinit();
    fresh.cancel();
    var cooperative = CooperativeAgent{ .role = "coop", .reply = "fine" };
    try fresh.register(cooperative.agent());
    var ok_result = try fresh.run(.{ .id = "cancel_2", .instruction = "run" });
    defer ok_result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), ok_result.outputs.len);
    try std.testing.expectEqualStrings("fine", ok_result.outputs[0].content);
    try std.testing.expectEqual(@as(usize, 1), cooperative.calls);
}

const WaitingAgent = struct {
    started: *std.atomic.Value(bool),
    role: []const u8,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *WaitingAgent = @ptrCast(@alignCast(ptr));
        self.started.store(true, .release);
        var spins: usize = 0;
        while (!ctx.isCancelled() and spins < 200_000_000) : (spins += 1) {
            std.atomic.spinLoopHint();
            if (spins % 1024 == 0) std.Thread.yield() catch {};
        }
        if (ctx.isCancelled()) return error.AgentCancelled;
        return ctx.allocator.dupe(u8, "timed out waiting");
    }

    fn agent(self: *WaitingAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm cancel can be requested from another thread" {
    var started = std.atomic.Value(bool).init(false);
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();

    var waiter = WaitingAgent{ .started = &started, .role = "waiter" };
    try swarm_inst.register(waiter.agent());

    const Canceller = struct {
        fn run(sw: *Swarm, flag: *std.atomic.Value(bool)) void {
            var spins: usize = 0;
            while (!flag.load(.acquire) and spins < 200_000_000) : (spins += 1) {
                std.atomic.spinLoopHint();
                if (spins % 1024 == 0) std.Thread.yield() catch {};
            }
            sw.cancel();
        }
    };
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{ &swarm_inst, &started });
    try std.testing.expectError(error.SwarmCancelled, swarm_inst.run(.{ .id = "cancel_thread", .instruction = "wait" }));
    thread.join();
    try std.testing.expect(swarm_inst.cancel_token.isCancelled());
}

const CancelAfterSuccessAgent = struct {
    swarm: *Swarm,
    role: []const u8,
    reply: []const u8,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *CancelAfterSuccessAgent = @ptrCast(@alignCast(ptr));
        self.swarm.cancel();
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *CancelAfterSuccessAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm cancellation aborts a parallel fan out and releases worker outputs" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;
    swarm_inst.parallel = true;

    var starter = CancelAfterSuccessAgent{ .swarm = &swarm_inst, .role = "starter", .reply = "ok" };
    var started = std.atomic.Value(bool).init(true);
    _ = &started;
    var waiter = WaitingAgent{ .started = &started, .role = "waiter" };
    try swarm_inst.register(starter.agent());
    try swarm_inst.register(waiter.agent());

    try std.testing.expectError(error.SwarmCancelled, swarm_inst.run(.{ .id = "cancel_par", .instruction = "parallel" }));
}

const ConcurrencyProbe = struct {
    const Shared = struct {
        limit: usize,
        active: std.atomic.Value(usize),
        violation: std.atomic.Value(usize),
        overlapped: std.atomic.Value(usize),

        fn init(limit: usize) Shared {
            return .{
                .limit = limit,
                .active = std.atomic.Value(usize).init(0),
                .violation = std.atomic.Value(usize).init(0),
                .overlapped = std.atomic.Value(usize).init(0),
            };
        }
    };

    role: []const u8,
    reply: []const u8,
    calls: usize = 0,
    shared: *Shared,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *ConcurrencyProbe = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        const current = self.shared.active.fetchAdd(1, .acq_rel) + 1;
        if (current > self.shared.limit) _ = self.shared.violation.fetchAdd(1, .acq_rel);

        var spins: usize = 0;
        while (spins < 50_000_000) : (spins += 1) {
            const active = self.shared.active.load(.acquire);
            if (active > self.shared.limit) {
                _ = self.shared.violation.fetchAdd(1, .acq_rel);
                break;
            }
            if (active >= self.shared.limit) break;
            std.atomic.spinLoopHint();
        }
        if (self.shared.active.load(.acquire) >= self.shared.limit) {
            _ = self.shared.overlapped.fetchAdd(1, .acq_rel);
        }

        // Hold the slot for a bounded time so an over-spawning pool overlaps.
        spins = 0;
        while (spins < 200_000) : (spins += 1) {
            if (self.shared.active.load(.acquire) > self.shared.limit) {
                _ = self.shared.violation.fetchAdd(1, .acq_rel);
                break;
            }
            std.atomic.spinLoopHint();
        }
        _ = self.shared.active.fetchSub(1, .acq_rel);
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *ConcurrencyProbe) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm parallel fan out bounds concurrency with max_concurrency" {
    // max_concurrency = 1 runs inline on the calling thread (never overlaps).
    var serial_shared = ConcurrencyProbe.Shared.init(1);
    var serial = Swarm.init(std.testing.allocator);
    defer serial.deinit();
    serial.strategy = .fan_out;
    serial.parallel = true;
    serial.max_concurrency = 1;

    var a = ConcurrencyProbe{ .role = "a", .reply = "one", .shared = &serial_shared };
    var b = ConcurrencyProbe{ .role = "b", .reply = "two", .shared = &serial_shared };
    var c = ConcurrencyProbe{ .role = "c", .reply = "three", .shared = &serial_shared };
    try serial.register(a.agent());
    try serial.register(b.agent());
    try serial.register(c.agent());

    var serial_result = try serial.run(.{ .id = "conc_1", .instruction = "serial" });
    defer serial_result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), serial_result.outputs.len);
    try std.testing.expectEqualStrings("a", serial_result.outputs[0].role);
    try std.testing.expectEqualStrings("one", serial_result.outputs[0].content);
    try std.testing.expectEqualStrings("c", serial_result.outputs[2].role);
    try std.testing.expectEqual(@as(usize, 0), serial_shared.violation.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), a.calls);

    // max_concurrency = 2 uses a two-worker pool for four agents; no agent
    // may ever observe more than two concurrent runs.
    var pooled_shared = ConcurrencyProbe.Shared.init(2);
    var pooled = Swarm.init(std.testing.allocator);
    defer pooled.deinit();
    pooled.strategy = .fan_out;
    pooled.parallel = true;
    pooled.max_concurrency = 2;

    var p1 = ConcurrencyProbe{ .role = "p1", .reply = "r1", .shared = &pooled_shared };
    var p2 = ConcurrencyProbe{ .role = "p2", .reply = "r2", .shared = &pooled_shared };
    var p3 = ConcurrencyProbe{ .role = "p3", .reply = "r3", .shared = &pooled_shared };
    var p4 = ConcurrencyProbe{ .role = "p4", .reply = "r4", .shared = &pooled_shared };
    try pooled.register(p1.agent());
    try pooled.register(p2.agent());
    try pooled.register(p3.agent());
    try pooled.register(p4.agent());

    var pooled_result = try pooled.run(.{ .id = "conc_2", .instruction = "pooled" });
    defer pooled_result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), pooled_result.outputs.len);
    try std.testing.expectEqualStrings("p1", pooled_result.outputs[0].role);
    try std.testing.expectEqualStrings("r1", pooled_result.outputs[0].content);
    try std.testing.expectEqualStrings("p4", pooled_result.outputs[3].role);
    try std.testing.expectEqualStrings("r4", pooled_result.outputs[3].content);
    try std.testing.expectEqual(@as(usize, 0), pooled_shared.violation.load(.acquire));
    try std.testing.expect(pooled_shared.overlapped.load(.acquire) >= 2);
    try std.testing.expectEqual(@as(usize, 1), p1.calls);
    try std.testing.expectEqual(@as(usize, 1), p4.calls);
    try std.testing.expectEqual(@as(usize, 0), pooled_shared.active.load(.acquire));
}

test "swarm worker pool isolates failures" {
    var pooled = Swarm.init(std.testing.allocator);
    defer pooled.deinit();
    pooled.strategy = .fan_out;
    pooled.parallel = true;
    pooled.max_concurrency = 2;

    var first = TestAgent{ .role = "first", .reply = "one" };
    var bad = FlakyAgent{ .role = "bad", .failures_before_success = 5 };
    var last = TestAgent{ .role = "last", .reply = "three" };
    try pooled.register(first.agent());
    try pooled.register(bad.agent());
    try pooled.register(last.agent());

    var result = try pooled.run(.{ .id = "conc_fail", .instruction = "pool" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqualStrings("first", result.outputs[0].role);
    try std.testing.expectEqualStrings("last", result.outputs[1].role);
    try std.testing.expectEqual(@as(usize, 1), result.failed.len);
    try std.testing.expectEqualStrings("bad", result.failed[0].role);
    try std.testing.expectEqualStrings("AgentUnavailable", result.failed[0].error_name);
}

test "swarm bounded pool observes cancellation and releases worker outputs" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;
    swarm_inst.parallel = true;
    swarm_inst.max_concurrency = 2;

    var starter = CancelAfterSuccessAgent{ .swarm = &swarm_inst, .role = "starter", .reply = "ok" };
    var started = std.atomic.Value(bool).init(true);
    var waiter_a = WaitingAgent{ .started = &started, .role = "waiter_a" };
    var waiter_b = WaitingAgent{ .started = &started, .role = "waiter_b" };
    try swarm_inst.register(starter.agent());
    try swarm_inst.register(waiter_a.agent());
    try swarm_inst.register(waiter_b.agent());

    try std.testing.expectError(error.SwarmCancelled, swarm_inst.run(.{ .id = "cancel_pool", .instruction = "pool" }));
}

const BudgetAgent = struct {
    role: []const u8,
    reply: []const u8,
    spend: u64 = 0,
    calls: usize = 0,
    seen_budget: ?*TokenBudget = null,
    observed_previous_buf: [128]u8 = undefined,
    observed_previous_len: usize = 0,

    fn run(ptr: *anyopaque, ctx: *const SwarmContext) anyerror![]u8 {
        const self: *BudgetAgent = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.seen_budget = ctx.budget;
        ctx.chargeTokens(self.spend);
        if (ctx.previous_output) |previous| {
            const len = @min(previous.len, self.observed_previous_buf.len);
            @memcpy(self.observed_previous_buf[0..len], previous[0..len]);
            self.observed_previous_len = len;
        }
        return ctx.allocator.dupe(u8, self.reply);
    }

    fn agent(self: *BudgetAgent) SwarmAgent {
        return .{ .role = self.role, .ptr = @ptrCast(self), .vtable = &.{ .run = run } };
    }
};

test "swarm token budget stops scheduling further agents" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;
    swarm_inst.token_budget = 10;

    var a = BudgetAgent{ .role = "a", .reply = "a", .spend = 6 };
    var b = BudgetAgent{ .role = "b", .reply = "b", .spend = 6 };
    var c = BudgetAgent{ .role = "c", .reply = "c", .spend = 0 };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());
    try swarm_inst.register(c.agent());

    var result = try swarm_inst.run(.{ .id = "budget_seq", .instruction = "work" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.budget_exhausted);
    try std.testing.expectEqual(@as(u64, 12), result.tokens_used);
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
    try std.testing.expectEqual(@as(usize, 0), c.calls);
    try std.testing.expect(a.seen_budget != null);
    try std.testing.expect(a.seen_budget == b.seen_budget);
}

test "swarm accounts reported tokens even without a budget ceiling" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;

    var a = BudgetAgent{ .role = "a", .reply = "a", .spend = 4 };
    var b = BudgetAgent{ .role = "b", .reply = "b", .spend = 5 };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());

    var result = try swarm_inst.run(.{ .id = "budget_unlimited", .instruction = "work" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(!result.budget_exhausted);
    try std.testing.expectEqual(@as(u64, 9), result.tokens_used);
    try std.testing.expectEqual(@as(usize, 2), result.outputs.len);
}

test "swarm token budget skips parallel jobs once exhausted" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .fan_out;
    swarm_inst.parallel = true;
    swarm_inst.max_concurrency = 1;
    swarm_inst.token_budget = 5;

    var a = BudgetAgent{ .role = "a", .reply = "a", .spend = 10 };
    var b = BudgetAgent{ .role = "b", .reply = "b", .spend = 0 };
    var c = BudgetAgent{ .role = "c", .reply = "c", .spend = 0 };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());
    try swarm_inst.register(c.agent());

    var result = try swarm_inst.run(.{ .id = "budget_par", .instruction = "work" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.budget_exhausted);
    try std.testing.expectEqual(@as(u64, 10), result.tokens_used);
    try std.testing.expectEqual(@as(usize, 1), result.outputs.len);
    try std.testing.expectEqualStrings("a", result.outputs[0].role);
    try std.testing.expectEqual(@as(usize, 1), a.calls);
    try std.testing.expectEqual(@as(usize, 0), b.calls);
    try std.testing.expectEqual(@as(usize, 0), c.calls);
}

test "swarm token budget stops a debate mid-round and keeps snapshots valid" {
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .debate;
    swarm_inst.max_rounds = 3;
    swarm_inst.stop_on_consensus = false;
    swarm_inst.token_budget = 10;

    var a = BudgetAgent{ .role = "a", .reply = "a", .spend = 6 };
    var b = BudgetAgent{ .role = "b", .reply = "b", .spend = 0 };
    try swarm_inst.register(a.agent());
    try swarm_inst.register(b.agent());

    var result = try swarm_inst.run(.{ .id = "debate_budget", .instruction = "debate" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(result.budget_exhausted);
    try std.testing.expectEqual(@as(u64, 12), result.tokens_used);
    try std.testing.expectEqual(@as(usize, 2), result.rounds);
    try std.testing.expectEqual(@as(usize, 3), result.outputs.len);
    try std.testing.expectEqual(@as(usize, 1), b.calls);

    var snapshot = try SwarmSnapshot.fromResult(std.testing.allocator, "debate_budget", .debate, &result);
    defer snapshot.deinit(std.testing.allocator);
    const json = try snapshot.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    var loaded = try SwarmSnapshot.fromJson(std.testing.allocator, json);
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), loaded.rounds);
}

test "swarm caps previous_output handed to the next agent without truncating recorded output" {
    const long_reply = "PREFIX-0123456789abcdefghijklmnopqrstuvwxyz-SUFFIX";
    var swarm_inst = Swarm.init(std.testing.allocator);
    defer swarm_inst.deinit();
    swarm_inst.strategy = .sequential;
    swarm_inst.max_shared_output_bytes = 12;

    var producer = BudgetAgent{ .role = "producer", .reply = long_reply, .spend = 0 };
    var consumer = BudgetAgent{ .role = "consumer", .reply = "ok", .spend = 0 };
    try swarm_inst.register(producer.agent());
    try swarm_inst.register(consumer.agent());

    var result = try swarm_inst.run(.{ .id = "shared_cap", .instruction = "work" });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(long_reply, result.outputs[0].content);
    try std.testing.expect(consumer.observed_previous_len > 0);
    const observed = consumer.observed_previous_buf[0..consumer.observed_previous_len];
    try std.testing.expect(std.mem.startsWith(u8, observed, "[..."));
    try std.testing.expect(std.mem.endsWith(u8, observed, long_reply[long_reply.len - 12 ..]));
    try std.testing.expect(observed.len < long_reply.len);
}
