# Memory Module

Agent memory store for persisting and recalling structured entries across sessions. Follows the same `{ ptr, vtable }` dispatch pattern as other zaibase modules.

## Module Layout

```
src/memory/
├── root.zig       # Module exports
├── store.zig      # MemoryEntry, MemoryQuery, MemoryStore vtable
├── episodic.zig   # EpisodicMemory (ring-buffer, in-memory)
└── file_store.zig # FileMemoryStore (JSONL persistence)
```

## API Reference

### MemoryEntry

The unit of memory — a structured observation, decision, or fact.

```zig
const entry = zaibase.memory.MemoryEntry{
    .id = "mem_01",          // Unique identifier
    .key = "decision.retry", // Human-readable label
    .value = "{\"strategy\":\"backoff\"}", // Structured value
    .tags = &.{"retry", "http"},
    .ts_unix_ms = 1000,      // Timestamp
    .ttl_ms = 0,             // 0 = permanent
};
```

### MemoryQuery

Filter parameters for `recall()`:

```zig
const query = zaibase.memory.MemoryQuery{
    .key = "decision.retry", // Exact key match
    .tag = "http",           // Tag filter (any tag match)
    .search = "retry",       // Substring in key or value
    .limit = 32,             // Max results (newest-first)
    .since_ms = 1000,        // Only entries at or after this timestamp
};
```

### MemoryStore

```zig
pub fn store(self, entry: MemoryEntry) StoreError!void;
pub fn recall(self, allocator, query: MemoryQuery) StoreError![]MemoryEntry;
pub fn forget(self, id: []const u8) StoreError!void;
pub fn count(self) usize;
pub fn clear(self) void;
```

### EpisodicMemory

Default in-memory ring-buffer implementation. Drops oldest entry when full.

```zig
var mem = zaibase.memory.EpisodicMemory.init(allocator, 1024);
defer mem.deinit();
var store = mem.asMemoryStore();
try store.store(entry);
```

### FileMemoryStore

JSONL-backed implementation of the same vtable: entries survive process
restarts. `init` / `initOptions` load an existing file (a missing file is an
empty store, an empty file is valid, a malformed line fails with
`error.InvalidEntry`); `store` / `forget` rewrite the file atomically
(`<path>.tmp` + rename) and roll back the in-memory change when the write
fails with `error.StorageFailure`. The `path` is borrowed and must outlive the
store.

```zig
var mem = try zaibase.memory.FileMemoryStore.initOptions(allocator, io, "memory.jsonl", 1024);
defer mem.deinit();
var store = mem.asMemoryStore();
try store.store(entry);
const hits = try store.recall(allocator, .{ .tag = "http", .limit = 8 });
defer {
    for (hits) |*hit| {
        var owned = hit.*;
        owned.deinit(allocator);
    }
    allocator.free(hits);
}
```

- **File format**: one JSON object per line with
  `id`, `key`, `value`, `tags`, `ts_unix_ms`, `ttl_ms`; strings are encoded
  through `std.json`, so quotes and newlines round-trip safely. Files are
  read up to 16 MiB on open.
- **Capacity**: `init` is unlimited (0); `initOptions(..., capacity)` evicts
  the oldest entry when full, matching `EpisodicMemory`. On load an oversized
  file is trimmed to the newest `capacity` entries.
- **Recall** has the same semantics as `EpisodicMemory` (newest-first,
  `key` / `search` / `tag` / `since_ms` / `limit`, results are deep clones
  owned by the caller).
- **Errors**: `store` returns `EntryAlreadyExists` for a duplicate id;
  `forget` returns `EntryNotFound`; I/O failures surface as
  `MemoryStore.StoreError.StorageFailure`.
- **clear caveat**: the `MemoryStore` vtable signature returns `void`, so
  `clear` empties memory first and swallows a persistence failure (the empty
  state is still persisted on the next successful mutation).

---

