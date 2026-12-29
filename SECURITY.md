# Security Policy

## Supported versions

The `master` branch and the most recent release tag receive security fixes.
Older tags are best-effort only.

## Reporting a vulnerability

Please **do not** open a public issue, discussion or PR that discloses the
problem. Instead:

1. Use GitHub's private vulnerability reporting on the repository's
   **Security → Report a vulnerability** page when it is enabled. If that
   page is not available, open a minimal issue asking the maintainers for a
   private channel — do not include vulnerability details in the issue.
2. Include a minimal description, affected files/versions and, when safe, a
   proof of concept or reproduction steps.

You can expect an initial acknowledgement within a few days. Please give the
maintainers a reasonable window to patch and publish a release before any
public disclosure.

## Scope notes

- zaibase is a substrate library: API keys, gateway authentication, tool
  approval UX and sandboxing of consumer tools mostly live in the product
  layer. Security helpers under `src/core/security/` (`path_safety`,
  `env_filter`, `injection`, `url`) and the tool policy hooks are opt-in
  building blocks, not a complete sandbox.
- Built-in logging supports field redaction; avoid logging secrets and keep
  `RedactMode.strict` enabled in production.
- Network providers run on the injected `effects.HttpClient`; TLS and
  endpoint configuration are provided by the native client and product config.
