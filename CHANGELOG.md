# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.1.0] - 2026-12-28

### Added

- Prometheus metrics (opt-in): `require "mcp/prometheus"` and register
  `MCP::PrometheusCollector.new(server)`. It exports requests, JSON-RPC errors,
  tool calls, durations, sessions and subscriptions. Needs the shard
  [prometheus](https://github.com/threez/prometheus.cr) and Crystal >= 1.22.
- `Server#add_observer` with `Server::Observer`, for other kinds of monitoring.

## [1.0.2] - 2026-12-27

### Fixed

- Numbers beyond 32 or 64 bits no longer raise `OverflowError`. An error
  response with a huge `code` ended the stdio server and client loops; a huge
  integer argument mirrored into a header answered `500`.
- Malformed `roots/list` and sampling answers are rejected instead of raising
  in the handler, and a `null` argument for a property with a boolean schema
  no longer fails the call.
- `notifications/initialized` no longer counts as the handshake. A stdio
  client that sent it right behind `initialize` got "Already initialized".
- The client sends `MCP-Protocol-Version` with `notifications/initialized`.
- **Security:** without a session and a principal, `notifications/cancelled`
  over HTTP is ignored. Any client could cancel the requests of others by
  guessing the request id.
- **Security:** behind an `OAuth::ResourceServer`, an `HTTPHandler` without
  `path:` answered requests to every other path (even `/mcp/`) without a token.
  It now passes them on. Setups with `path:`, as in the README, were not affected.
- `Subscription#close` stops delivery from legacy servers too.
- A slow request that finished just as it was switched to SSE could change the
  headers of the finished response.
- TLS failures and unreachable or malformed authorization servers raise
  `TransportError` like every other connection problem.
- `UriTemplate#expand` encodes a space in a query as `%20`, which `match`
  understands, and `{+a,b}` and `{#a,b}` match comma-separated values.

## [1.0.0] - 2026-12-19

First release.

### Added

- **Protocol:** MCP revision 2026-07-28 (per-request `_meta`,
  `server/discover`, multi round-trip requests, `subscriptions/listen`,
  `ttlMs`/`cacheScope`) and the legacy revisions 2025-11-25, 2025-06-18 and
  2025-03-26 (`initialize`, sessions, server-to-client requests, batches) on
  the same endpoint.
- **Server:** tools (input/output schema validation, annotations, icons,
  `x-mcp-header`), resources, resource templates (RFC 6570 matching with
  path-traversal protection), prompts, completion, progress, logging,
  cancellation, pagination, list-change and resource-update notifications.
  Elicitation (form and URL, including `-32042` on 2025-11-25), sampling
  (with tools) and roots work the same in both eras: through MRTR with an
  encrypted, bound `requestState` in 2026-07-28 and as real requests in the
  legacy era.
- **DSL** (`MCP::Server.build`) and annotations (`@[MCP::Tool]`,
  `@[MCP::Resource]`, `@[MCP::Prompt]`) that derive input schemas from
  method signatures.
- **Transports:** stdio (concurrent requests, stdout protection, size
  limits) and Streamable HTTP as a plain `HTTP::Handler` for `HTTP::Server`,
  mux or Kemal: header/body validation, JSON or SSE replies, Host/Origin
  checks against DNS rebinding, legacy sessions, GET stream and resumable
  SSE streams (`Last-Event-ID`, priming, SSE polling).
- **Client** with era negotiation and fallback, MRTR handling, stdio
  (with process tree cleanup), HTTP (sessions, resumption, reconnects) and
  in-memory transports, output schema validation, a result cache honouring
  `ttlMs`, and `elicitation.form.applyDefaults`.
- **OAuth:** `MCP::OAuth::ResourceServer` (RFC 9728 metadata, bearer
  challenges, audience and scope checks, step-up via `ctx.require_scopes!`,
  RFC 7662 introspection) and `MCP::OAuth::Authorizer` for clients
  (discovery, dynamic registration, client ID metadata documents,
  pre-registration, PKCE, resource indicators, RFC 9207 issuer checks,
  scope step-up, refresh, authorization server binding).
- **Testing:** specs including regression cases from the TypeScript and
  Python SDK suites, validation of server output against the official
  `schema.json` of each revision, and fixtures that pass the official MCP
  conformance suite (servers and clients, including OAuth) in CI.

[Unreleased]: https://github.com/threez/mcp.cr/compare/v1.0.2...HEAD
[1.0.2]: https://github.com/threez/mcp.cr/compare/v1.0.0...v1.0.2
[1.0.0]: https://github.com/threez/mcp.cr/releases/tag/v1.0.0
