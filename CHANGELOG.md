# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security

- `HTTPHandler` checks the `Host` header against `allowed_hosts` (default:
  local names only) to block DNS rebinding; origins must belong to an
  allowed host. **Remote deployments must pass `allowed_hosts`.**
- Resource template variables reject path traversal (`..`, `/`, `\`, NUL)
  unless `allow_unsafe: true`; a rejected URI no longer falls through to
  another template.
- `requestState` is now encrypted (AES-256-CTR + HMAC-SHA256), bound to the
  server name, and every rejection uses the same error; secrets must be at
  least 32 bytes.
- Size limits for stdio messages, batches (100) and client SSE events;
  `max_subscriptions`; a full session store answers 503 instead of evicting.
- Repeated `Host`/`Origin`/routing headers are rejected; only canonical
  Base64 is accepted in header sentinels; integer headers must be plain
  decimal within ±2^53.

### Fixed

- Negative or malformed pagination cursors returned list tails instead of
  -32602.
- An `initialize` carrying modern `_meta` created a legacy session (now
  -32601); a second `initialize` is rejected; stdio connections keep the era
  of their first request.
- Error responses carry the request id when it is readable.
- Unhandled exceptions answer -32603 in-band (HTTP 200), never 500.
- Legacy clients: a disconnect no longer cancels the request;
  `notifications/cancelled` over HTTP and session DELETE abort requests; an
  abandoned server-to-client request sends `notifications/cancelled`.
- Batches only on 2025-03-26 and never with `initialize`; modern
  notifications are header-validated; responses are rejected on the modern
  path.
- `null` progress tokens / `requestState` / `inputResponses` are treated as
  absent; legacy wires never carry non-object `structuredContent`.
- Unknown methods answer -32601 before envelope validation;
  `server/discover` and -32022 advertise modern versions only.
- Query template variables keep a literal `+`.
- Client: never cancels `initialize`; total request deadline; legacy
  cancellation over HTTP; re-initialization after session expiry; SSE
  resumption with `Last-Event-ID`; GET stream reconnects; `outputSchema`
  validation; re-list and retry after -32020; tool cache eviction on
  `tools/list_changed`; reserved headers cannot be overridden; modern-era
  server requests are dropped; elicitation is answered only on versions
  that define it; safer era negotiation (loop guard, no downgrade on
  network errors, silent stdio servers fall back to legacy).

### Added

- OAuth: `MCP::OAuth::ResourceServer` (RFC 9728 metadata, bearer challenges,
  audience/scope checks, `ctx.oauth`, `ctx.require_scopes!`, RFC 7662
  introspection) and `MCP::OAuth::Authorizer` for clients (discovery, DCR,
  CIMD, pre-registration, PKCE, resource indicators, iss validation, step-up,
  refresh, authorization server binding), wired into `Client.http(auth:)`.
  Passes all non-extension auth scenarios of the official conformance suite.
- The client waits for the legacy GET stream to be established after
  `initialize`, so server requests sent on it right away are not lost
  (found by the official conformance suite).
- Client `elicitation.form.applyDefaults`: `on_elicit(apply_defaults: true)`
  fills omitted form fields with schema defaults.
- Sampling with tools: `tools`/`tool_choice` on sampling requests, gated by
  the `sampling.tools` capability (`Client#on_sample(tools: true)`), with
  tool_use/tool_result message validation and `SamplingResult#tool_uses`.
- Client result cache honouring `ttlMs` (capped at 24h), evicted by list
  change and `resources/updated` notifications.
- URL elicitation required (`-32042`, 2025-11-25): `Context#url_elicitation`,
  `Server#complete_url_elicitation` with `notifications/elicitation/complete`,
  and automatic completion-and-retry in the client (MRTR in the modern era).
- The stdio client terminates processes the server started (recorded with
  `pgrep -P` before shutdown) when closing.
- Server-side SSE resumability for legacy sessions: event ids, priming
  events with `retry` (2025-11-25), an in-memory `EventStore`, replay via
  `GET` + `Last-Event-ID` (own session only) and `Context#close_stream`
  for SSE polling.
- Fixture server and client for the official MCP conformance suite
  (`make conformance-suite`).

## [0.1.0] - 2026-12-19

### Added

- MCP server for protocol revisions 2026-07-28 (per-request `_meta`,
  `server/discover`, multi round-trip requests with signed `requestState`,
  `subscriptions/listen`, `ttlMs`/`cacheScope`) and 2025-11-25, 2025-06-18,
  2025-03-26 (`initialize`, sessions, server-to-client requests, batches).
- Tools (input/output schema validation, annotations, icons), resources,
  resource templates (RFC 6570 matching), prompts, completion, progress,
  logging, cancellation and pagination.
- stdio transport (concurrent requests, stdout protection) and Streamable
  HTTP as an `HTTP::Handler` (header/body validation with `x-mcp-header`,
  JSON or SSE replies, Origin checks, legacy sessions and GET stream).
- Block DSL and `MCP::Annotated` (`@[MCP::Tool]`, `@[MCP::Resource]`,
  `@[MCP::Prompt]`).
- MCP client with era negotiation and fallback, MRTR handling, stdio, HTTP
  and in-memory transports.
- Conformance check of server output against the official JSON schemas.
