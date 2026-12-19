# Streamable HTTP inside a Kemal app.
#
#   crystal run examples/kemal_server.cr
require "kemal"
require "../src/mcp"

server = MCP::Server.build(name: "mcp-cr-kemal", version: MCP::VERSION) do
  tool "hello" do
    input { string :name, required: true }
    call { |args, _ctx| "Hello #{args.string("name")}" }
  end
end

# Add your authentication handler before it; MCP only sees /mcp.
use MCP::HTTPHandler.new(server, path: "/mcp")

get "/" { "an ordinary Kemal route" }

Kemal.config.host_binding = "127.0.0.1"
Kemal.run(8080)
