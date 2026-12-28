require "json"
require "log"
require "base64"
require "uri"
require "http"
require "openssl/hmac"
require "digest/sha256"
require "crypto/subtle"
require "random/secure"
require "wait_group"

# `MCP` implements the [Model Context Protocol](https://modelcontextprotocol.io)
# for Crystal: a server (with a block DSL and an annotation layer) and a client.
#
# Both eras of the protocol are supported on the same endpoint:
#
# * **modern** – revision `2026-07-28`: stateless, per-request `_meta`,
#   `server/discover`, multi round-trip requests (MRTR).
# * **legacy** – revisions `2025-11-25`, `2025-06-18` and `2025-03-26`:
#   `initialize` handshake, optional HTTP sessions, server-to-client requests.
#
# ```
# require "mcp"
#
# server = MCP::Server.build(name: "demo", version: "1.0.0") do
#   tool "echo" do
#     description "Echoes the input"
#     input { string :text, required: true }
#     call { |args, _ctx| args.string("text") }
#   end
# end
#
# server.run_stdio
# ```
module MCP
  VERSION = "1.1.0"

  Log = ::Log.for("mcp")
end

require "./mcp/json_rpc"
require "./mcp/protocol/versions"
require "./mcp/protocol/types"
require "./mcp/protocol/content"
require "./mcp/schema"
require "./mcp/uri_template"
require "./mcp/header_value"
require "./mcp/results"
require "./mcp/arguments"
require "./mcp/server/outbound"
require "./mcp/server/definitions"
require "./mcp/server/request_state"
require "./mcp/server/session"
require "./mcp/server/inputs"
require "./mcp/server/context"
require "./mcp/server/subscriptions"
require "./mcp/server/observer"
require "./mcp/server/server"
require "./mcp/server/dsl"
require "./mcp/server/annotations"
require "./mcp/server/transport/stdio"
require "./mcp/server/transport/event_store"
require "./mcp/server/transport/sse"
require "./mcp/server/transport/http"
require "./mcp/oauth/resource_server"
require "./mcp/oauth/client"
require "./mcp/client/errors"
require "./mcp/client/transport"
require "./mcp/client/transport/sse_parser"
require "./mcp/client/transport/stdio"
require "./mcp/client/transport/http"
require "./mcp/client/transport/memory"
require "./mcp/client/client"
