require "./spec_helper"

private def legacy_only(server : MCP::Server) : MCP::Server
  server.protocol_versions = MCP::Protocol::LEGACY_VERSIONS.dup
  server
end

# Simulates a pre-2026 server that knows nothing about modern requests: it
# rejects them with a plain-text 400 like many legacy implementations do.
class LegacyGate
  include HTTP::Handler

  def call(context)
    if context.request.headers["MCP-Protocol-Version"]? == MODERN
      context.response.status_code = 400
      context.response.print "Bad Request: No valid session ID provided"
    else
      call_next(context)
    end
  end
end

private def exercise(client : MCP::Client) : Nil
  client.list_tools.map(&.name).should contain "echo"
  client.call_tool("echo", {"text" => "hi"}).text.should eq "hi"
  r = client.call_tool("add", {"a" => 1, "b" => 2})
  r.structured.should eq json({"sum" => 3})
  r.error?.should be_false
  client.call_tool("fail").error?.should be_true
  client.read_resource("demo://items/5").first.text.should eq "item 5"
  client.list_resources.map(&.uri).should eq ["demo://status"]
  client.list_resource_templates.map(&.uri_template).should eq ["demo://items/{id}"]
  client.list_prompts.map(&.name).should eq ["greet"]
  client.get_prompt("greet", {"name" => "Bo"}).messages.first.content.as(MCP::Protocol::TextContent).text.should eq "Hello Bo"
  client.complete("ref/prompt", "greet", "name", "c").values.should eq ["carol"]
  expect_raises(MCP::Error, /Unknown tool/) { client.call_tool("nope") }
  client.ping
end

private def with_confirm_handler(client : MCP::Client) : MCP::Client
  client.on_elicit do |params|
    params["message"].should eq "Proceed?"
    MCP::Protocol::ElicitResult.accept({"ok" => JSON::Any.new(true)})
  end
  client
end

describe MCP::Client do
  describe "in memory (stdio framing)" do
    it "speaks the modern protocol to a dual-era server" do
      client = MCP::Client.memory(demo_server)
      client.connect
      client.era.should eq MCP::Protocol::Era::Modern
      client.protocol_version.should eq MODERN
      client.server_info.not_nil!["name"].should eq "demo"
      client.instructions.should eq "demo instructions"
      exercise(client)
      client.close
    end

    it "falls back to initialize for legacy-only servers" do
      client = MCP::Client.memory(legacy_only(demo_server))
      client.connect
      client.era.should eq MCP::Protocol::Era::Legacy
      client.protocol_version.should eq LEGACY
      exercise(client)
      client.close
    end

    it "can be forced to the legacy era" do
      client = MCP::Client.memory(demo_server)
      client.connect(MCP::Protocol::Era::Legacy)
      client.era.should eq MCP::Protocol::Era::Legacy
      exercise(client)
      client.close
    end

    it "answers MRTR input requests transparently" do
      client = with_confirm_handler(MCP::Client.memory(demo_server))
      client.call_tool("confirm").text.should eq "confirmed"
      answers = ["x", "y"]
      multi = MCP::Client.memory(demo_server)
      multi.on_elicit { |_p| MCP::Protocol::ElicitResult.accept({"v" => JSON::Any.new(answers.shift)}) }
      multi.call_tool("two_rounds").text.should eq "x+y"
      client.close
      multi.close
    end

    it "answers legacy server-to-client requests" do
      client = with_confirm_handler(MCP::Client.memory(legacy_only(demo_server)))
      client.call_tool("confirm").text.should eq "confirmed"
      client.close
    end

    it "fails clearly without a handler" do
      server = demo_server
      client = MCP::Client.memory(server)
      expect_raises(MCP::Error, /elicitation/) { client.call_tool("confirm") }
      client.close
    end

    it "supports sampling and roots" do
      server = demo_server
      server.add_tool(MCP::Protocol::Tool.new("ask", MCP::Schema.new.to_any)) do |_a, ctx|
        answers = ctx.request_inputs do |b|
          b.sample(:llm, "2+2?", max_tokens: 10)
          b.roots(:roots)
        end
        "#{answers.sample(:llm).text} #{answers.roots(:roots).map(&.uri).join(",")}"
      end
      [MCP::Protocol::Era::Modern, MCP::Protocol::Era::Legacy].each do |era|
        client = MCP::Client.memory(server)
        client.on_sample do |params|
          params["maxTokens"].should eq 10
          json({"role" => "assistant", "content" => {"type" => "text", "text" => "4"}, "model" => "m"})
        end
        client.on_roots { [MCP::Protocol::Root.new("file:///work")] }
        client.connect(era)
        client.call_tool("ask").text.should eq "4 file:///work"
        client.close
      end
    end

    it "reports progress" do
      client = MCP::Client.memory(demo_server)
      seen = [] of Float64
      client.call_tool("slow", {"steps" => 3}, progress: ->(p : MCP::Client::Progress) { seen << p.progress; nil })
      seen.should eq [1.0, 2.0, 3.0]
      client.close
    end

    it "times out and cancels" do
      server = demo_server
      client = MCP::Client.memory(server)
      client.timeout = 100.milliseconds
      expect_raises(MCP::Client::TimeoutError) { client.call_tool("sleepy", {"ms" => 2000}) }
      client.timeout = 5.seconds
      client.call_tool("echo", {"text" => "still alive"}).text.should eq "still alive"
      client.close
    end

    it "listens for change notifications" do
      server = demo_server
      client = MCP::Client.memory(server)
      received = Channel(String).new(10)
      sub = client.listen(tools: true, uris: ["demo://status"]) { |n| received.send(n.method) }
      sub.wait_acknowledged.should be_true
      sub.acknowledged.not_nil!["toolsListChanged"].should be_true
      server.remove_tool("echo")
      server.notify_resource_updated("demo://status")
      received.receive.should eq "notifications/tools/list_changed"
      received.receive.should eq "notifications/resources/updated"
      sub.close
      sleep 50.milliseconds
      server.subscriptions.size.should eq 0
      client.close
    end

    it "listens on legacy servers" do
      server = legacy_only(demo_server)
      client = MCP::Client.memory(server)
      received = Channel(String).new(10)
      client.listen(uris: ["demo://status"]) { |n| received.send(n.method) }
      server.notify_resource_updated("demo://status")
      received.receive.should eq "notifications/resources/updated"
      client.close
    end
  end

  describe "over stdio (subprocess)" do
    binary = "#{__DIR__}/../bin/spec-stdio-server"

    before_all do
      status = Process.run("crystal", ["build", "#{__DIR__}/../examples/stdio_server.cr", "-o", binary],
        output: STDOUT, error: STDERR)
      raise "failed to build example" unless status.success?
    end

    it "talks to a real process, including one that prints to stdout" do
      client = MCP::Client.stdio(binary)
      client.connect
      client.era.should eq MCP::Protocol::Era::Modern
      client.call_tool("noisy").text.should eq "still fine"
      client.call_tool("countdown", {"from" => 2}).text.should eq "liftoff"
      client.on_elicit { |_p| MCP::Protocol::ElicitResult.decline }
      client.call_tool("confirm_delete", {"path" => "/x"}).error?.should be_true
      client.close
      client.transport.as(MCP::Client::StdioTransport).process.not_nil!.terminated?.should be_true
    end

    it "talks legacy to the same binary" do
      client = MCP::Client.stdio(binary)
      client.protocol_versions = ["2025-06-18"]
      client.connect
      client.era.should eq MCP::Protocol::Era::Legacy
      client.protocol_version.should eq "2025-06-18"
      client.call_tool("echo", {"text" => "x"}).text.should eq "x"
      client.close
    end
  end

  describe "over HTTP" do
    it "speaks modern HTTP including x-mcp-header mirroring" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        client = with_confirm_handler(MCP::Client.http(url + "/mcp"))
        exercise(client)
        client.era.should eq MCP::Protocol::Era::Modern
        client.call_tool("region", {"region" => "Zürich", "shard" => 3}).text.should eq "Zürich"
        client.call_tool("confirm").text.should eq "confirmed"
        seen = [] of Float64
        client.call_tool("slow", {"steps" => 2}, progress: ->(p : MCP::Client::Progress) { seen << p.progress; nil })
        seen.should eq [1.0, 2.0]
        client.close
      end
    end

    it "uses legacy sessions with a legacy-only server" do
      server = legacy_only(demo_server)
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        client = with_confirm_handler(MCP::Client.http(url + "/mcp"))
        exercise(client)
        client.era.should eq MCP::Protocol::Era::Legacy
        client.transport.as(MCP::Client::HTTPTransport).session_id.should_not be_nil
        client.call_tool("confirm").text.should eq "confirmed"
        received = Channel(String).new(10)
        client.listen(uris: ["demo://status"]) { |n| received.send(n.method) }
        sleep 100.milliseconds
        server.notify_tools_changed
        select
        when m = received.receive then m.should eq "notifications/tools/list_changed"
        when timeout(2.seconds) then fail "no legacy notification"
        end
        server.sessions.size.should eq 1
        client.close
        server.sessions.size.should eq 0
      end
    end

    it "falls back when the server rejects modern requests with a plain 400" do
      with_http_server([LegacyGate.new, MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        client = MCP::Client.http(url + "/mcp")
        client.connect
        client.era.should eq MCP::Protocol::Era::Legacy
        client.call_tool("echo", {"text" => "y"}).text.should eq "y"
        client.close
      end
    end

    it "sends configured headers (authentication)" do
      principal = ->(r : HTTP::Request) { r.headers["Authorization"]?.try(&.lchop("Bearer ")) }
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp", principal: principal)] of HTTP::Handler) do |url|
        client = MCP::Client.http(url + "/mcp", headers: HTTP::Headers{"Authorization" => "Bearer tok"})
        client.call_tool("whoami").text.should eq "tok"
        client.close
      end
    end

    it "raises transport errors" do
      client = MCP::Client.http("http://127.0.0.1:1/mcp")
      expect_raises(MCP::Client::TransportError) { client.call_tool("x") }
    end
  end
end
