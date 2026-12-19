require "./spec_helper"
require "mux"

# A stand-in for an application's own authentication middleware: it
# authenticates and passes the identity on in a header.
class TokenAuth
  include HTTP::Handler

  def call(context)
    context.request.headers.delete("X-Principal")
    if context.request.headers["Authorization"]? == "Bearer good"
      context.request.headers["X-Principal"] = "user:alice"
      call_next(context)
    else
      context.response.status_code = 401
    end
  end
end

PRINCIPAL = ->(r : HTTP::Request) { r.headers["X-Principal"]? }

describe "framework integration" do
  it "mounts on mux behind authentication" do
    mux = Mux::Router.new
    mux.get("/health", &.response.print("ok"))
    mux.add_handler("/mcp", MCP::HTTPHandler.new(demo_server, principal: PRINCIPAL))
    with_http_server([TokenAuth.new, mux] of HTTP::Handler) do |url|
      HTTP::Client.post(url + "/mcp", headers: mcp_headers("tools/list"), body: modern_request(1, "tools/list")).status_code.should eq 401
      client = MCP::Client.http(url + "/mcp", headers: HTTP::Headers{"Authorization" => "Bearer good"})
      client.call_tool("whoami").text.should eq "user:alice"
      client.close
      HTTP::Client.get(url + "/health", headers: HTTP::Headers{"Authorization" => "Bearer good"}).body.should eq "ok"
    end
  end
end

describe "Kemal integration" do
  it "mounts as Kemal middleware behind authentication" do
    binary = "#{__DIR__}/../bin/spec-kemal-app"
    status = Process.run("crystal", ["build", "#{__DIR__}/support/kemal_app.cr", "-o", binary], output: STDOUT, error: STDERR)
    raise "failed to build kemal app" unless status.success?
    port = TCPServer.open("127.0.0.1", 0, &.local_address.port)
    process = Process.new(binary, env: {"PORT" => port.to_s}, output: :inherit, error: :inherit)
    begin
      url = "http://127.0.0.1:#{port}"
      50.times do
        break if (HTTP::Client.get(url + "/").status_code == 200 rescue false)
        sleep 100.milliseconds
      end
      HTTP::Client.get(url + "/").body.should eq "kemal root"
      HTTP::Client.post(url + "/mcp", headers: mcp_headers("tools/list"), body: modern_request(1, "tools/list")).status_code.should eq 401
      client = MCP::Client.http(url + "/mcp", headers: HTTP::Headers{"Authorization" => "Bearer good"})
      client.call_tool("whoami").text.should eq "kemal:alice"
      client.connect
      client.close
    ensure
      process.terminate
      process.wait
    end
  end
end
