# Contributing to zaibase

Thanks for considering a contribution. zaibase is a zero-dependency Zig substrate
library; changes should keep it small, explicit and dependency-free.

## Ground rules

- Read [references/RULES.md](references/RULES.md) before changing code. It
  documents the vtable pattern, named error sets, allocator conventions,
  JSON handling and testing expectations.
- Keep `build.zig.zon` free of external dependencies.
- Do not add new top-level directories under `src/`; see
  [VNEXT_GROWTH_RULES.md](VNEXT_GROWTH_RULES.md) for the allowed module list.
- Stay substrate-only: prompt assembly, routing, UI and product logic belong
  in the consuming product layer.
- New public API needs a doc comment, a test, and an architecture doc update
  when it changes a module's behaviour.
- Public API must not widen error sets to `anyerror` (existing vtable
  boundaries may keep it only until documented otherwise).

## Development environment

- Zig **0.17.1** (see `build.zig.zon` `minimum_zig_version`).
- No external dependencies, no code generation, no external network access
  required for the test suite (integration tests use a loopback socket and
  local subprocesses; the MCP stdio and checkpoint-resume integration tests
  are skipped on Windows).
- Configured CI targets: Ubuntu x86_64 and macOS (`macos-15-intel`; macOS
  arm64 is verified locally). Windows is not yet supported — the
  `x86_64-windows-gnu` cross build first fails in
  `src/effects/process_runner.zig` because its timeout path uses POSIX
  `waitpid` (later blockers are not evaluated).

## Build, test and format

```bash
zig build              # compile the library and every example
zig build test         # unit, integration and robustness tests (src/, tests/, offline)
zig build fmt          # check formatting of src/, examples/ and tests/
zig build bench        # run the ReleaseSmall benchmark + size gate
```

All tests use `std.testing.allocator` and must finish with **0 leaks** and
**0 crashes**. Format with `zig fmt src examples tests` before opening a PR.

## Pull requests

1. Keep the change focused: one module or one capability per PR.
2. Add or update tests:
   - unit tests live next to the code in `src/**`;
   - end-to-end tests (loopback HTTP, subprocess, file persistence) live in
     `tests/integration.zig`;
   - deterministic fuzz/malformed-input and concurrency stress tests live in
     `tests/robustness.zig`.
3. Run the full gate locally: `zig build fmt && zig build && zig build test`.
4. Update `README.md` / `docs/architecture/*.md` when user-visible behaviour
   changes, and add an entry under `CHANGELOG.md` → `Unreleased`.
5. Describe what changed and what you verified in the PR body.

## Commit messages

Use short imperative subjects (`feat: …`, `fix: …`, `docs: …`, `test: …`,
`chore: …`) and explain the "why" in the body when it is not obvious.

## Reporting security issues

Please do not open a public issue for vulnerabilities. See
[SECURITY.md](SECURITY.md).
