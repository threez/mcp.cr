# Kemal app used by spec/frameworks_spec.cr (run as a subprocess because
# Kemal keeps global state).
require "kemal"
require "../../src/mcp"

class KemalAuth < Kemal::Handler
  def call(context)
    context.request.headers.delete("X-Principal")
    return call_next(context) if context.request.path == "/"
    if context.request.headers["Authorization"]? == "Bearer good"
      context.request.headers["X-Principal"] = "kemal:alice"
      call_next(context)
    else
      context.response.status_code = 401
    end
  end
end

server = MCP::Server.build(name: "kemal", version: "1") do
  tool "whoami" do
    call { |_args, ctx| ctx.principal || "anonymous" }
  end
end

use KemalAuth.new
use MCP::HTTPHandler.new(server, path: "/mcp", principal: ->(r : HTTP::Request) { r.headers["X-Principal"]? })
get "/" { "kemal root" }

Kemal.config.host_binding = "127.0.0.1"
Kemal.config.port = ENV["PORT"].to_i
Kemal.config.env = "production"
Kemal.config.logging = false
Kemal.run
