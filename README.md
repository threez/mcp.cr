# mcp [![CI](https://github.com/threez/mcp.cr/actions/workflows/ci.yml/badge.svg)](https://github.com/threez/mcp.cr/actions/workflows/ci.yml) [![https://threez.github.io/mcp.cr/](https://badgen.net/badge/api/documentation/green)](https://threez.github.io/mcp.cr/)

A [Model Context Protocol](https://modelcontextprotocol.io) server **and**
client for Crystal.

- Speaks the current revision **2026-07-28** (stateless, per-request `_meta`,
  `server/discover`, multi round-trip requests, `subscriptions/listen`, cache
  hints) **and** the legacy revisions **2025-11-25 / 2025-06-18 / 2025-03-26**
  (`initialize`, sessions, server-to-client requests), on the same endpoint.
- Transports: **stdio** (any stream) and **Streamable HTTP** as a plain
  `HTTP::Handler`, so it mounts in a bare `HTTP::Server`, [mux](https://github.com/threez/mux.cr)
  or [Kemal](https://kemalcr.com) behind your own authentication.
- A block **DSL** and an **annotation** layer (`@[MCP::Tool]`) that derives
  input schemas from method signatures.
- Tested against the official JSON schemas of every supported revision.

## Installation

```yaml
dependencies:
  mcp:
    github: threez/mcp.cr
    version: ~> 1.0
```

## Server

```crystal
require "mcp"

server = MCP::Server.build(name: "fbsd-hv", version: "0.1.0") do
  instructions "Manage throwaway FreeBSD VMs"
  cache ttl: 30.seconds, scope: :private

  tool "vm_exec" do
    title "Run command in VM"
    description "Runs a shell command in a VM and returns its output"
    annotations destructive: true, idempotent: false, open_world: false
    input do
      string :vm, required: true, description: "VM name", header: "Vm" # mirrored as Mcp-Param-Vm
      string :command, required: true
      integer :timeout, minimum: 1
    end
    output do
      integer :exit_code, required: true
      string :stdout, required: true
    end
    call do |args, ctx|
      answer = ctx.elicit(:confirm, "Run `#{args.string("command")}` on #{args.string("vm")}?") do
        boolean :ok, required: true
      end
      next MCP.error_result("declined by user") unless answer.accepted? && answer["ok"].as_bool

      ctx.progress(0.5, total: 1.0, message: "running")
      MCP.structured({exit_code: 0, stdout: "..."}) # also mirrored as a text block
    end
  end

  resource "hv://status", name: "Host status", mime_type: "application/json" do |ctx|
    {ok: true}.to_json
  end

  resource_template "hv://vm/{name}", name: "VM", mime_type: "application/json" do |vars, ctx|
    find_vm(vars["name"]).try(&.to_json) # nil => "resource not found"
  end

  prompt "debug_vm" do
    argument :vm, required: true
    get { |args, ctx| "Investigate why #{args["vm"]} fails to boot" }
  end

  complete prompt: "debug_vm", argument: "vm" do |value, _other_args, ctx|
    vm_names.select(&.starts_with?(value))
  end
end
```

Tool handlers return a `String`, a content block (`MCP.text`,
`MCP::Protocol::ImageContent`, ...), an array of blocks, `MCP.structured(...)`,
`MCP::ToolResult`, `JSON::Any` or `nil`. Arguments are validated against the
input schema before the handler runs. Invalid arguments and raised exceptions
become `isError` results, so the model sees them. Raise `MCP::Error` for a
protocol error instead.

### Annotations

```crystal
class VMTools
  include MCP::Annotated

  enum Mode
    Soft
    Hard
  end

  @[MCP::Tool(description: "Stop a VM", destructive: true, params: {vm: "VM name"}, headers: {vm: "Vm"})]
  def vm_stop(vm : String, mode : Mode = Mode::Soft, ctx : MCP::Context? = nil) : String
    "stopped #{vm} (#{mode}) for #{ctx.try(&.principal)}"
  end

  @[MCP::Resource(uri: "hv://vm/{name}/config", name: "vm-config", mime_type: "application/json")]
  def config(name : String)
    {name: name}
  end

  @[MCP::Prompt(description: "Debug a VM")]
  def debug(vm : String, detail : String? = nil)
    "Debug #{vm} #{detail}"
  end
end

server.register(VMTools.new)
```

The input schema comes from the types. `String`, `Bool`, integers and
floats map directly, enums become string enums, and `Array(T)` and
`Hash(String, T)` are supported. Arguments with a default or a nilable type
are optional. An argument typed `MCP::Context` receives the context.

### Serving

```crystal
# stdio (fd 1 is redirected to stderr, so a stray `puts` cannot corrupt the protocol)
server.run_stdio

# Streamable HTTP, bare
HTTP::Server.new([MyAuth.new, MCP::HTTPHandler.new(server, path: "/mcp")]).listen("127.0.0.1", 8080)

# mux
mux.add_handler("/mcp", MCP::HTTPHandler.new(server))

# Kemal
use MCP::HTTPHandler.new(server, path: "/mcp")
```

`MCP::HTTPHandler` options:

| option | default | |
|---|---|---|
| `path` | `nil` | only handle this path (`nil`: everything the router hands over) |
| `principal` | `nil` | `->(req : HTTP::Request) { ... }` – identity set by your auth middleware; `ctx.principal`, binds sessions and MRTR state |
| `allowed_hosts` | `localhost`, `127.0.0.1`, `[::1]` | accepted `Host` values, port optional (`["*"]` disables); **list your public host names when serving remotely** – this is the DNS-rebinding protection |
| `allowed_origins` | allowed hosts | accepted `Origin` values (`"*"` for any); by default an origin passes when its host is an allowed host |
| `sessions` | `true` | legacy `initialize` creates `Mcp-Session-Id` sessions |
| `stream_long_requests` | `true` | switch slow requests to SSE with keep-alives (also detects disconnects and cancels) |
| `max_body_size` | 4 MiB | larger bodies get `413` |
| `resumable` | `true` | legacy session streams get event ids (2025-11-25: plus a priming event) and are kept in `event_store` for `Last-Event-ID` replay; `ctx.close_stream` ends a stream early (SSE polling) |

Requests with a foreign `Host` or `Origin`, or a repeated routing header, get
`403`/`400`. For legacy (2025) clients a dropped connection does not cancel
the request (they send `notifications/cancelled`, which is honoured);
DELETE of a session aborts its running requests. Session-store exhaustion
answers `503` rather than evicting live sessions.

The library does no authentication itself. Put your own handler in front
and pass the identity on, for example in a header that the `principal` proc
reads (strip that header from incoming requests first).

### Asking the client: elicitation, sampling and roots

```crystal
answers = ctx.request_inputs do |b|
  b.elicit(:name, "Your name?") { string :name, required: true }
  b.sample(:summary, "Summarize: ...", max_tokens: 200)
  b.roots(:roots)
end
answers.elicit(:name)["name"].as_s
answers.sample(:summary).text
answers.roots(:roots)
```

Sampling can offer tools to the client's LLM (`b.sample(:k, messages,
max_tokens: 200, tools: [tool])`); `answers.sample(:k).tool_uses` lists the
calls to run, and the conversation continues with `tool_result` messages.
The client must declare it with `client.on_sample(tools: true) { ... }`.
`client.on_elicit(apply_defaults: true) { ... }` fills fields the user left
empty with the schema defaults (`elicitation.form.applyDefaults`).

How this works depends on the protocol era:

- **Modern (2026-07-28)** uses multi round-trip requests. If an answer is
  missing, the handler is aborted and the client receives an `input_required`
  result. The client then **retries the whole request** with the answers.
  **Handlers must therefore be safe to re-run up to their input request, so
  do side effects afterwards.** Answers and `ctx.state` from earlier rounds
  are carried in `requestState`, which is encrypted and authenticated
  (AES-256-CTR plus HMAC-SHA256) and bound to the server name, the method,
  the parameters, the principal and an expiry. If you run several server
  instances behind a load balancer, give them the same `secret:` (at least
  32 bytes).
- **Legacy** eras send a real JSON-RPC request to the client and wait for
  the answer.

For out-of-band interactions (OAuth, payment) use
`ctx.url_elicitation(id, message, url)`: modern clients get it through MRTR,
2025-11-25 clients get error `-32042` until your app calls
`server.complete_url_elicitation(id)`, which also sends
`notifications/elicitation/complete`. The client handles both and retries.

If the client did not declare the capability, the request fails with
`-32021` (modern) or `-32602` (legacy).

### Notifications

`add_tool`/`remove_tool` (and the resource and prompt equivalents) notify
subscribers automatically. Call `server.notify_resource_updated(uri)` when
a resource changes. Modern clients subscribe with `subscriptions/listen`;
legacy clients use `resources/subscribe` and the session stream (stdio or
HTTP GET). `server.close` ends all subscriptions gracefully.

### Other knobs

`server.max_subscriptions`, `server.page_size` (pagination), `cache_ttl`/`cache_scope` (`ttlMs` /
`cacheScope`), `protocol_versions` (restrict eras), `input_timeout`,
`request_state_ttl`, `keepalive_interval`, `logging` (the deprecated logging
capability; `ctx.log_info(...)` etc.).

### Prometheus metrics

`MCP::PrometheusCollector` exports the requests and tool calls of a server. It is
opt-in and needs the shard [prometheus](https://github.com/threez/prometheus.cr)
and Crystal >= 1.22. Add it to your `shard.yml`:

```yaml
dependencies:
  prometheus:
    github: threez/prometheus.cr
    version: ~> 0.4
```

Then load the collector explicitly:

```crystal
require "mcp"
require "mcp/prometheus"
require "prometheus/server"

registry = Prometheus::Registry.new
registry.register MCP::PrometheusCollector.new(server)

metrics = Prometheus::Server.new(registry, port: 9464)
spawn { metrics.listen }
```

The metrics, with their labels in parentheses:

- `mcp_server_requests_total` (`method`, `outcome`) – `ok`, `error` or `cancelled`
- `mcp_server_request_errors_total` (`method`, `code`) – JSON-RPC errors
- `mcp_server_request_duration_seconds` (`method`) – histogram
- `mcp_server_requests_in_flight`
- `mcp_server_tool_calls_total` (`tool`, `outcome`) – `ok`, `error`, `cancelled` or `input_required`
- `mcp_server_tool_duration_seconds` (`tool`) – histogram
- `mcp_server_sessions` – legacy HTTP sessions
- `mcp_server_subscriptions` – open `subscriptions/listen` streams

About the labels and values:

- Every series has the label `server`, the name of the server. Use
  `PrometheusCollector.new({"a" => server, "b" => other})` or `add` to export several.
- A tool that raises or returns an error result has the outcome `error`, but its
  request is `ok`: to the protocol it is an answer like any other.
- Clients cannot create series: unknown methods are `other`, and calls of unknown
  tools only count as failed requests.
- HTTP requests that are rejected before they reach the server (foreign `Host`,
  unknown session, malformed JSON) are not counted.

For other kinds of monitoring include `MCP::Server::Observer` in a class of your
own and pass it to `server.add_observer`.

## OAuth

The server side is a resource server in front of the MCP endpoint (RFC 9728
metadata, `401`/`403` challenges, audience and scope checks):

```crystal
auth = MCP::OAuth::ResourceServer.new("https://mcp.example.com/mcp", ["https://auth.example.com"],
  verifier: MCP::OAuth::Introspection.new("https://auth.example.com/introspect", "rs", "secret").to_proc,
  scopes_supported: ["mcp:read", "mcp:write"], required_scopes: ["mcp:read"])
HTTP::Server.new([auth, MCP::HTTPHandler.new(server, path: "/mcp", allowed_hosts: ["mcp.example.com"],
  principal: MCP::OAuth.principal)])
```

The verifier is any `String -> MCP::OAuth::TokenInfo?` (JWT validation,
introspection, a database). Tools read the token with `ctx.oauth` and ask for
more with `ctx.require_scopes!("mcp:write")`, which answers
`403 insufficient_scope` so the client steps up.

The client side is `MCP::OAuth::Authorizer`: protected resource and
authorization server discovery (RFC 9728, RFC 8414, OpenID Connect), client
registration (pre-registered, client ID metadata document, RFC 7591), the
authorization code flow with PKCE, RFC 8707 resource indicators, RFC 9207
issuer checks, scope step-up, refresh, and re-registration when the server
moves to another authorization server:

```crystal
redirect = "http://127.0.0.1:8976/callback"
auth = MCP::OAuth::Authorizer.new(redirect_uri: redirect,
  user_agent: MCP::OAuth.loopback_user_agent(redirect) { |url| Process.run("xdg-open", [url.to_s]) })
client = MCP::Client.http("https://mcp.example.com/mcp", auth: auth)
```

Credentials and tokens are kept per authorization server in a `Store`
(in memory by default; implement it to persist them securely).

## Client

```crystal
client = MCP::Client.stdio("./bin/my-server")
# client = MCP::Client.http("https://host/mcp", headers: HTTP::Headers{"Authorization" => "Bearer ..."})

client.on_elicit { |params| MCP::Protocol::ElicitResult.accept({"ok" => JSON::Any.new(true)}) }
client.on_sample { |params| JSON.parse(%({"role":"assistant","content":{"type":"text","text":"..."},"model":"m"})) }
client.on_roots { [MCP::Protocol::Root.new("file:///work")] }

client.connect # probes server/discover, falls back to initialize for legacy servers
client.list_tools
result = client.call_tool("vm_exec", {"vm" => "web", "command" => "uptime"},
  progress: ->(p : MCP::Client::Progress) { puts p.progress; nil })
result.text
result.structured

sub = client.listen(tools: true, uris: ["hv://status"]) { |notification| p notification.method }
sub.close
client.close
```

The client handles MRTR and legacy server-to-client requests through the
registered handlers. It validates `structuredContent` against cached output
schemas, retries once after a header mismatch, re-initializes expired legacy
sessions, resumes dropped legacy SSE streams with `Last-Event-ID` and
reconnects the legacy GET stream. A request timeout is a total deadline
(keep-alives and progress do not extend it). Results the server marks cacheable
(`ttlMs`) are reused while fresh (capped by `max_cache_ttl`, off with
`cache = false`) and evicted by the matching change notifications. Over HTTP it mirrors `x-mcp-header` parameters and
drops tools whose header annotations are invalid. For tests,
`MCP::Client.memory(server)` connects to a server in the same process.

## Development

```sh
make spec         # crystal spec --order=random
make lint         # ameba
make conformance        # checks recorded server messages against the official
                        # schema.json of each revision (python3.11 + jsonschema)
make conformance-suite  # runs the official @modelcontextprotocol/conformance suite
                        # (Node.js) against examples/conformance_server.cr and
                        # examples/conformance_client.cr
```

Interop with the official tooling:

```sh
crystal build examples/stdio_server.cr -o bin/demo-stdio
npx @modelcontextprotocol/inspector --cli ./bin/demo-stdio --method tools/list
claude mcp add mcp-cr-demo -- $PWD/bin/demo-stdio
```

Not implemented: the tasks and skills extensions, the deprecated 2024-11-05
HTTP+SSE transport, and the OAuth extensions (client credentials, DPoP,
enterprise-managed authorization, workload identity).

## Contributors

- [Vincent Landgraf](https://github.com/threez) - creator and maintainer
