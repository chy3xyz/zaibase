# Core Module

Shared primitives used by every other module: the error model, the validation
engine and small security helpers. Structured logging lives under
`src/core/logging/` and is documented separately in [logging.md](logging.md).

## Module Layout

```
src/core/
├── root.zig         # Module exports (error_model, logging, validation, security)
├── error.zig        # Domain, code constants, AppError, mapping helpers
├── logging/         # Logger, records, fields, redaction, sinks (see logging.md)
├── validation/      # Values, rules, validator, reports, rule suites
└── security/        # path_safety, env_filter, injection, url helpers
```

## Error Model

`error.zig` defines stable string codes grouped by domain (core, validation,
config, runtime, service, provider, channel, tool, security, logging) and a
plain-data `AppError` that can cross module and process boundaries.

```zig
pub const AppError = struct {
    code: []const u8,
    message: []const u8,
    user_message: ?[]const u8 = null,
    retryable: bool = false,
    target: ?[]const u8 = null,
    details_json: ?[]const u8 = null,
};
```

- Builders: `AppError.init`, `.withUserMessage`, `.withRetryable`,
  `.withTarget`, `.withDetailsJson`.
- Helper constructors: `core.error_model.internal`, `methodNotFound`,
  `timeout`, `validationFailed` (plus `fromTimeout` and
  `fromSecurityDenied`).
- Mapping: `fromKind` / `fromErrorName` / `fromInternalError` convert Zig
  errors into stable `AppError` values using a `MappingContext`;
  `fromValidationReport` turns a failed `ValidationReport` into an
  `AppError` (using `VALIDATION_RISK_CONFIRMATION_REQUIRED` when the report
  requires risk confirmation).
- Introspection: `hasKnownCodePrefix`, `domainForCode` and
  `kindForErrorName` classify codes and error names back to domains/kinds.

```zig
const err = zaibase.core.error_model.validationFailed(
    "invalid request",
    "{\"issues\":[{\"path\":\"params.name\"}]}",
);
```

## Validation

The validator works on a typed, schema-driven value tree rather than raw JSON:

- `ValidationValue` is a tagged union of `string`, `integer`, `boolean`,
  `float`, `object` (`[]ValidationField`), `array` (`[]ValidationValue`)
  and `null`; it provides `kind`, `clone` and `deinit`.
- `ValidationField` pairs a `key` with a `ValidationValue`.
- `FieldDefinition` describes one field: `key`, `required`, `sensitive`,
  `requires_restart`, `value_kind`, `rules`, nested `children`,
  `element_kind`, `element_rules` and `element_fields`.
- `ValidationRule` covers basic checks (`non_empty_string`, string/array
  length, integer/float ranges, `enum_string`, prefix/suffix,
  `risk_confirmation`) and security checks (`path_no_traversal`,
  `path_within_roots`, `secret_ref_id`, `url_protocol`,
  `hostname_or_ipv4`, `port`, `command_id_allowed`).
- `ValidatorOptions` selects `ValidationMode` (`request`,
  `config_write`, `config_load`, `security_check`), a path prefix, strict
  unknown-field rejection and risk confirmation.

```zig
const FieldDefinition = zaibase.core.validation.FieldDefinition;
const definitions = [_]FieldDefinition{
    .{
        .key = "name",
        .required = true,
        .value_kind = .string,
        .rules = &.{.non_empty_string},
    },
};
var validator = zaibase.core.validation.Validator.init(allocator, definitions[0..], .{});
var report = try validator.validateObject(&.{
    .{ .key = "name", .value = .{ .string = "demo" } },
});
defer report.deinit();
```

`ValidationReport` owns cloned `ValidationIssue` entries and provides
`addIssue`, `appendClonedFrom`, `add`, `issueCount`,
`countBySeverity`, `hasErrors`, `isOk`, `hasWarnings`,
`requiresRiskConfirmation`, `primaryIssue` and `writeJson` (which emits
issue details as raw JSON). The rule suites `rules_basic`, `rules_security`
and `rules_config` implement built-in checks for requests, config edits and
security-sensitive fields; `ConfigRule` models cross-field config
constraints consumed by the config write pipeline.

## Security Helpers

- `security.path_safety.resolveSafePath(base, requested)` rejects paths
  containing `..` or NUL bytes and absolute paths that do not start with
  `base`. The check is lexical (no canonicalisation); treat it as a
  first-line guard and resolve real paths when symlinks matter.
- `security.env_filter.isSensitiveKey(key)` performs a case-insensitive
  substring match for `PASSWORD`, `SECRET`, `TOKEN`, `CREDENTIAL`,
  `API_KEY` and `PRIVATE_KEY` (up to the first 256 bytes).
- `security.injection.scanForInjection(text)` scans the first 4096 bytes
  case-insensitively for a small built-in set of prompt-injection phrases and
  returns `InjectionAlert{ .pattern }` on a hit.
- `security.url.isPrivateAddress(host)` recognises `localhost`, `127.*`,
  `10.*`, `192.168.*` and `172.16`–`172.31` hosts.
