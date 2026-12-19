require "./spec_helper"

# Counts requests per JSON-RPC method before passing them on.
class MethodCounter
  include HTTP::Handler
  getter counts = Hash(String, Int32).new(0)

  def call(context)
    if method = context.request.headers["Mcp-Method"]?
      counts[method] += 1
    elsif context.request.method == "POST" && (body = context.request.body)
      text = body.gets_to_end
      context.request.body = IO::Memory.new(text)
      JSON.parse(text)["method"]?.try { |m| counts[m.as_s] += 1 }
    end
    call_next(context)
  end
end

private def cache_server(ttl : Time::Span) : {MCP::Server, Channel(String)}
  reads = Channel(String).new(100)
  server = MCP::Server.build(name: "c", version: "1") do
    cache ttl: ttl, scope: :private
    tool("echo") { call { |a, _c| a.to_h.to_json } }
    resource "c://a", name: "a" { |_ctx| reads.send("a"); "A" }
    resource "c://b", name: "b" { |_ctx| reads.send("b"); "B" }
  end
  {server, reads}
end

private def with_counted(server : MCP::Server, &)
  counter = MethodCounter.new
  with_http_server([counter, MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
    yield MCP::Client.http(url + "/mcp"), counter
  end
end

describe "client result cache" do
  it "does not cache results without a ttl" do
    server, _ = cache_server(Time::Span.zero)
    with_counted(server) do |client, counter|
      2.times { client.list_tools }
      counter.counts["tools/list"].should eq 2
    end
  end

  it "reuses fresh results and evicts on notifications" do
    server, _ = cache_server(1.minute)
    with_counted(server) do |client, counter|
      3.times { client.list_tools }
      counter.counts["tools/list"].should eq 1
      2.times { client.read_resource("c://a") }
      client.read_resource("c://b")
      counter.counts["resources/read"].should eq 2

      events = Channel(String).new(10)
      sub = client.listen(tools: true, uris: ["c://a"]) { |n| events.send(n.method) }
      sub.wait_acknowledged.should be_true
      server.add_tool(MCP::Protocol::Tool.new("new", MCP::Schema.new.to_any)) { |_a, _c| nil }
      events.receive.should eq "notifications/tools/list_changed"
      client.list_tools.map(&.name).should contain "new"
      counter.counts["tools/list"].should eq 2

      server.notify_resource_updated("c://a")
      events.receive.should eq "notifications/resources/updated"
      client.read_resource("c://a")
      client.read_resource("c://b")
      counter.counts["resources/read"].should eq 3
      sub.close
    end
  end

  it "caps lifetimes and can be disabled" do
    server, _ = cache_server(1.minute)
    with_counted(server) do |client, counter|
      client.max_cache_ttl = 50.milliseconds
      client.list_tools
      sleep 100.milliseconds
      client.list_tools
      counter.counts["tools/list"].should eq 2
      client.cache = false
      client.max_cache_ttl = 1.hour
      2.times { client.list_tools }
      counter.counts["tools/list"].should eq 4
    end
  end

  it "never caches in the legacy era" do
    server, _ = cache_server(1.minute)
    server.protocol_versions = MCP::Protocol::LEGACY_VERSIONS.dup
    with_counted(server) do |client, counter|
      2.times { client.list_tools }
      counter.counts["tools/list"].should eq 2
    end
  end
end
