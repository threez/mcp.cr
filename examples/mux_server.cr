# Streamable HTTP with the mux router, behind a bearer-token check.
#
#   crystal run examples/mux_server.cr
#   npx @modelcontextprotocol/inspector   # URL http://127.0.0.1:8080/mcp, header Authorization: Bearer secret
require "mux"
require "../src/mcp"

class BearerAuth
  include HTTP::Handler

  def initialize(@token : String)
  end

  def call(context)
    if context.request.headers["Authorization"]? == "Bearer #{@token}"
      context.request.headers["X-Principal"] = "demo-user"
      call_next(context)
    else
      context.response.status = :unauthorized
      context.response.headers["WWW-Authenticate"] = "Bearer"
    end
  end
end

server = MCP::Server.build(name: "mcp-cr-mux", version: MCP::VERSION) do
  tool "whoami" do
    description "Returns the authenticated principal"
    annotations read_only: true
    call { |_args, ctx| ctx.principal || "anonymous" }
  end
end

mux = Mux::Router.new
mux.add_handler("/mcp", MCP::HTTPHandler.new(server,
  principal: ->(req : HTTP::Request) { req.headers["X-Principal"]? }))

http = HTTP::Server.new([BearerAuth.new(ENV.fetch("MCP_TOKEN", "secret")), mux] of HTTP::Handler)
address = http.bind_tcp("127.0.0.1", 8080)
STDERR.puts "MCP endpoint: http://#{address}/mcp"
http.listen
