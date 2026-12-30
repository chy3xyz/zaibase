# Config Module

Configuration substrate: a vtable-backed store and change log, bootstrap
defaults, value loading with source reporting, and a write pipeline that
validates, diffs, redacts, persists and notifies.

## Module Layout

```
src/config/
├── root.zig    # Module exports
├── store.zig   # ConfigStore / ConfigChangeLog vtables + memory backends
├── defaults.zig# ConfigDefaults, ConfigDefaultEntry
├── loader.zig  # ConfigLoader, LoadedConfigValue, ConfigValueSource
├── parser.zig  # ConfigValueParser (raw / JSON strings to ValidationValue)
└── pipeline.zig# ConfigWritePipeline, ConfigWriteAttempt, hooks, side effects
```

## Store and Change Log

`ConfigStore` is a `{ ptr, vtable }` interface with two operations:

```zig
pub const VTable = struct {
    apply_validated_writes: *const fn (ptr: *anyopaque, updates: []const ValidationField) anyerror!ConfigWriteStats,
    read_value_json: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror!?[]u8,
};
```

`MemoryConfigStore` keeps flat and nested values (`StoredValue` supports
scalars, objects and arrays), returns copied JSON via `readValueJson`, and
exposes `get(path)`, `count()` and `serializeValidationValue` /
`serializeStoredValue`. `ConfigChangeLog` has an `append(entry)` vtable
method; `MemoryConfigChangeLog` stores copied `ConfigChangeLogEntry` items
(timestamp, path, restart flag, side-effect kind, old/new JSON).

Diff-related types in `store.zig`:

- `ConfigChangeKind`: `added`, `updated`, `unchanged`.
- `ConfigSideEffectKind`: `none`, `notify_runtime`, `reload_logging`,
  `refresh_providers`, `restart_required`.
- `ConfigChange`: path, kind, `changed`, `sensitive`,
  `requires_restart`, `side_effect_kind`, value kind and old/new JSON.
- `ConfigDiffSummary`: owned changes slice, `changed_count`,
  `requires_restart`.

## Defaults, Loader and Parser

`ConfigDefaults` holds `ConfigDefaultEntry{ path, value_kind, value_json }`
entries; `find(path)`, `valueJson(allocator, path)` and
`applyToStore(allocator, store)` seed a store with those defaults.

`ConfigLoader.init(allocator, store, defaults).loadValue(path)` resolves a
path to `LoadedConfigValue{ current_value_json, default_value_json, source }`:

- `runtime_store`: store has a value that differs from the default;
- `bootstrap_default`: the store value equals the default, or only a default
  exists;
- `unset`: neither exists.

`effectiveValueJson()` returns the current value or the default;
`present()` reports whether the store holds an explicit value.

Static helpers on `ConfigLoader`:

- `loadSnapshotJson(allocator, json_text, definitions)` flattens a nested
  JSON object according to the field definitions into `ValidationField`s
  (returns `error.InvalidConfigSnapshot` if the root is not an object).
- `loadSnapshotFile(...)` reads a JSON snapshot file (up to 1 MiB) and
  delegates to `loadSnapshotJson`.
- `loadEnvOverrides(allocator, definitions, prefix)` and
  `loadEnvOverridesFromPairs(...)` extract overrides from environment
  variables named `<PREFIX>_<PATH>` (uppercase, dots in the config path
  replaced by underscores, e.g. `APP_GATEWAY_PORT` for `gateway.port`).

`ConfigValueParser` converts raw strings or `std.json` values into typed
`ValidationValue` values for a given `ValueKind` (`parseRawValue`,
`parseJsonValue`, `parseJsonStdValue`).

## Write Pipeline

`ConfigWritePipeline` wires validation, a store, optional change log, side
effects, post-write hook, observer, event bus and logger. Constructors:

- `init(allocator, field_definitions, logger)` — validation only;
- `initWithRules(..., config_rules, logger)` — adds cross-field
  `ConfigRule` checks;
- `initWithStore(..., store, logger)`;
- `initWithDependencies(..., store, change_log, side_effect, post_write_hook,
  observer, event_bus, logger)`.

Operations:

- `validateWrite(updates, confirm_risk)` returns a `ValidationReport` using
  strict unknown-field validation and configured config rules.
- `applyWrite(updates, confirm_risk)` returns `ConfigWriteAttempt`:
  1. validate; on failure emit `config.validation_failed` and return the
     report without touching the store;
  2. build a diff summary against the store; sensitive fields are written to
     the diff summary as `"[REDACTED]"` and `requires_restart` aggregates
     changed fields that declare it;
  3. call `store.applyValidatedWrites`;
  4. append entries for changed fields to the change log (when configured);
  5. invoke `ConfigSideEffect.apply` for each changed field and the
     `ConfigPostWriteHook.afterWrite` once with a
     `ConfigPostWriteSummary`;
  6. log the write and emit `config.changed` to observer/event bus.
- `previewWrite(updates, confirm_risk)` validates and computes the diff
  without writing (requires a store).

`applyWrite` / `previewWrite` return `error.ConfigStoreNotConfigured` when
no store is attached. `ConfigWriteAttempt` exposes `report`, optional
`stats`, `diff_summary`, `change_log_count`, `side_effect_count`,
`post_write_hook_count`, `applied()`, `requiresRestart()` and
`deinit()`.

Side-effect classification: fields flagged `requires_restart` map to
`restart_required`; paths starting with `logging.` map to
`reload_logging`; paths starting with `providers.` map to
`refresh_providers`; all other changes map to `notify_runtime`.
`MemoryConfigSideEffectSink` and `MemoryConfigPostWriteHookSink` provide
recording implementations for tests and wiring.

```zig
const FieldDefinition = zaibase.core.validation.FieldDefinition;
const definitions = [_]FieldDefinition{
    .{ .key = "gateway.port", .required = true, .value_kind = .integer, .rules = &.{.port} },
};

var store = zaibase.config.MemoryConfigStore.init(allocator);
defer store.deinit();

const pipeline = zaibase.config.ConfigWritePipeline.initWithStore(
    allocator,
    definitions[0..],
    &.{},
    store.asConfigStore(),
    null,
);
var attempt = try pipeline.applyWrite(&.{
    .{ .key = "gateway.port", .value = .{ .integer = 8080 } },
}, false);
defer attempt.deinit();
```
