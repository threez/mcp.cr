require "./spec_helper"

# Client regression cases collected from the TypeScript and Python SDK test
# suites and the official conformance suite. `FakeMCP` plays scripted (and
# sometimes misbehaving) servers.

class FakeMCP
  include HTTP::Handler

  record Hit, http_method : String, message : JSON::Any?, headers : HTTP::Headers

  alias Script = HTTP::Server::Context, JSON::Any?, FakeMCP -> Nil

  getter hits = [] of Hit

  def initialize(@script : Script)
  end

  def call(context : HTTP::Server::Context) : Nil
    body = context.request.body.try(&.gets_to_end)
    message = body && !body.empty? ? JSON.parse(body) : nil
    @hits << Hit.new(context.request.method, message, context.request.headers.dup)
    @script.call(context, message, self)
  end

  def count(method : String) : Int32
    hits.count { |h| h.message.try(&.as_h?).try(&.["method"]?) == method }
  end

  def self.reply(context, id, result) : Nil
    context.response.content_type = "application/json"
    context.response.print({jsonrpc: "2.0", id: id, result: result}.to_json)
  end

  def self.error(context, status, id, code, message, data = nil) : Nil
    context.response.status_code = status
    context.response.content_type = "application/json"
    context.response.print({jsonrpc: "2.0", id: id, error: {code: code, message: message, data: data}}.to_json)
  end

  def self.sse(context, chunks : Array(String)) : Nil
    context.response.content_type = "text/event-stream"
    chunks.each do |chunk|
      context.response << chunk
      context.response.flush
    end
  end

  def self.event(message) : String
    "data: #{message.to_json}\n\n"
  end

  DISCOVER = {resultType: "complete", supportedVersions: [MODERN], capabilities: {tools: {} of String => String},
              ttlMs: 0, cacheScope: "private", _meta: {"io.modelcontextprotocol/serverInfo": {name: "fake", version: "1"}}}

  INITIALIZE = {protocolVersion: LEGACY, capabilities: {tools: {} of String => String}, serverInfo: {name: "fake", version: "1"}}
end

private def with_fake(script : FakeMCP::Script, &)
  fake = FakeMCP.new(script)
  with_http_server([fake] of HTTP::Handler) { |url| yield url + "/mcp", fake }
end

private def text_result(text : String)
  {resultType: "complete", content: [{type: "text", text: text}]}
end

private def tools_list(tools)
  {resultType: "complete", tools: tools, ttlMs: 0, cacheScope: "private"}
end

# Modern fake: discover plus a caller-provided handler for everything else.
private def modern_fake(&block : HTTP::Server::Context, JSON::Any, FakeMCP -> Nil) : FakeMCP::Script
  ->(ctx : HTTP::Server::Context, msg : JSON::Any?, fake : FakeMCP) do
    m = msg || return
    if m["method"]? == "server/discover"
      FakeMCP.reply(ctx, m["id"], FakeMCP::DISCOVER)
    elsif m["id"]? && m["method"]?
      block.call(ctx, m, fake)
    else
      ctx.response.status_code = 202
    end
    nil
  end
end

# Legacy fake: rejects modern requests like a 2025 server, then serves
# initialize and a caller-provided handler, with session "s1".
private def legacy_fake(&block : HTTP::Server::Context, JSON::Any?, FakeMCP -> Nil) : FakeMCP::Script
  ->(ctx : HTTP::Server::Context, msg : JSON::Any?, fake : FakeMCP) do
    if ctx.request.method == "POST" && ctx.request.headers["MCP-Protocol-Version"]? == MODERN
      ctx.response.status_code = 400
      ctx.response.print "Bad Request: No valid session ID provided"
    elsif (m = msg) && m["method"]? == "initialize"
      ctx.response.headers["Mcp-Session-Id"] = "s1"
      FakeMCP.reply(ctx, m["id"], FakeMCP::INITIALIZE)
    elsif ctx.request.method == "DELETE"
      ctx.response.status_code = 200
    elsif msg && msg["method"]? && !msg["id"]?
      ctx.response.status_code = 202
    else
      block.call(ctx, msg, fake)
    end
    nil
  end
end

describe "client regressions" do
  describe "era negotiation" do
    it "retries once with the version named by -32022" do
      first = true
      script = ->(ctx : HTTP::Server::Context, msg : JSON::Any?, _f : FakeMCP) do
        m = msg.not_nil!
        if first
          first = false
          FakeMCP.error(ctx, 400, m["id"], -32022, "Unsupported", {supported: [MODERN], requested: MODERN})
        else
          FakeMCP.reply(ctx, m["id"], FakeMCP::DISCOVER)
        end
        nil
      end
      with_fake(script) do |url, fake|
        client = MCP::Client.http(url)
        client.connect
        client.era.should eq MCP::Protocol::Era::Modern
        fake.count("server/discover").should eq 2
        fake.hits.all? { |h| h.headers["MCP-Protocol-Version"]? == MODERN }.should be_true
      end
    end

    it "does not loop on repeated -32022" do
      script = ->(ctx : HTTP::Server::Context, msg : JSON::Any?, _f : FakeMCP) do
        FakeMCP.error(ctx, 400, msg.not_nil!["id"], -32022, "Unsupported", {supported: [MODERN], requested: MODERN})
        nil
      end
      with_fake(script) do |url, fake|
        expect_raises(MCP::Error) { MCP::Client.http(url).connect }
        fake.count("server/discover").should eq 2
        fake.count("initialize").should eq 0
      end
    end

    it "does not fall back when -32022 names only modern versions it does not speak" do
      script = ->(ctx : HTTP::Server::Context, msg : JSON::Any?, _f : FakeMCP) do
        FakeMCP.error(ctx, 400, msg.not_nil!["id"], -32022, "Unsupported", {supported: ["2099-01-01"], requested: MODERN})
        nil
      end
      with_fake(script) do |url, fake|
        expect_raises(MCP::Error) { MCP::Client.http(url).connect }
        fake.count("initialize").should eq 0
      end
    end

    it "does not downgrade on a server error during the probe" do
      script = ->(ctx : HTTP::Server::Context, _msg : JSON::Any?, _f : FakeMCP) do
        ctx.response.status_code = 503
        ctx.response.print "busy"
        nil
      end
      with_fake(script) do |url, fake|
        expect_raises(MCP::Client::TransportError, /503/) { MCP::Client.http(url).connect }
        fake.count("initialize").should eq 0
      end
    end

    it "falls back to initialize when -32022 names only legacy versions" do
      script = ->(ctx : HTTP::Server::Context, msg : JSON::Any?, _f : FakeMCP) do
        m = msg.not_nil!
        case m["method"]?
        when "server/discover"
          FakeMCP.error(ctx, 400, m["id"], -32022, "Unsupported", {supported: [LEGACY], requested: MODERN})
        when "initialize"
          FakeMCP.reply(ctx, m["id"], FakeMCP::INITIALIZE)
        else
          ctx.response.status_code = 202
        end
        nil
      end
      with_fake(script) do |url, _fake|
        client = MCP::Client.http(url)
        client.connect
        client.era.should eq MCP::Protocol::Era::Legacy
      end
    end
  end

  describe "tool calls" do
    it "re-lists tools and retries once after a header mismatch" do
      lists = 0
      calls = 0
      script = modern_fake do |ctx, m, _fake|
        case m["method"]
        when "tools/list"
          lists += 1
          schema = lists == 1 ? {type: "object"} : {type: "object", properties: {region: {type: "string", "x-mcp-header": "Region"}}}
          FakeMCP.reply(ctx, m["id"], tools_list([{name: "t", inputSchema: schema}]))
        when "tools/call"
          calls += 1
          if ctx.request.headers["Mcp-Param-Region"]? == "eu"
            FakeMCP.reply(ctx, m["id"], text_result("ok"))
          else
            FakeMCP.error(ctx, 400, m["id"], -32020, "Header mismatch: missing Mcp-Param-Region")
          end
        end
      end
      with_fake(script) do |url, _fake|
        MCP::Client.http(url).call_tool("t", {"region" => "eu"}).text.should eq "ok"
        lists.should eq 2
        calls.should eq 2
      end
    end

    it "validates structuredContent against the outputSchema" do
      script = modern_fake do |ctx, m, _fake|
        case m["method"]
        when "tools/list"
          schema = {type: "object", properties: {sum: {type: "integer"}}, required: ["sum"]}
          FakeMCP.reply(ctx, m["id"], tools_list([{name: "good", inputSchema: {type: "object"}, outputSchema: schema},
                                                  {name: "bad", inputSchema: {type: "object"}, outputSchema: schema},
                                                  {name: "missing", inputSchema: {type: "object"}, outputSchema: schema},
                                                  {name: "failed", inputSchema: {type: "object"}, outputSchema: schema}]))
        when "tools/call"
          result = case m["params"]["name"].as_s
                   when "good"    then {resultType: "complete", content: [] of String, structuredContent: {sum: 1}}
                   when "bad"     then {resultType: "complete", content: [] of String, structuredContent: {sum: "x"}}
                   when "missing" then {resultType: "complete", content: [] of String}
                   else                {resultType: "complete", content: [{type: "text", text: "no"}], isError: true}
                   end
          FakeMCP.reply(ctx, m["id"], result)
        end
      end
      with_fake(script) do |url, _fake|
        client = MCP::Client.http(url)
        client.call_tool("good").structured.should eq json({"sum" => 1})
        expect_raises(MCP::Client::ClientError, /violates its outputSchema/) { client.call_tool("bad") }
        expect_raises(MCP::Client::ClientError, /no structuredContent/) { client.call_tool("missing") }
        client.call_tool("failed").error?.should be_true
      end
    end

    it "drops server requests in the modern era" do
      script = modern_fake do |ctx, m, _fake|
        case m["method"]
        when "tools/list"
          FakeMCP.reply(ctx, m["id"], tools_list([{name: "t", inputSchema: {type: "object"}}]))
        when "tools/call"
          FakeMCP.sse(ctx, [FakeMCP.event({jsonrpc: "2.0", id: "srv-1", method: "roots/list"}),
                            FakeMCP.event({jsonrpc: "2.0", id: m["id"], result: text_result("ok")})])
        end
      end
      with_fake(script) do |url, fake|
        client = MCP::Client.http(url)
        client.on_roots { [] of MCP::Protocol::Root }
        client.call_tool("t").text.should eq "ok"
        sleep 100.milliseconds
        fake.hits.none? { |h| h.message.try(&.as_h?).try(&.has_key?("result")) }.should be_true
      end
    end

    it "ignores 2026 vocabulary in legacy results" do
      script = legacy_fake do |ctx, msg, _fake|
        m = msg.not_nil!
        FakeMCP.reply(ctx, m["id"], {resultType: "input_required", ttlMs: 5, content: [{type: "text", text: "plain"}]})
      end
      with_fake(script) do |url, _fake|
        client = MCP::Client.http(url)
        r = client.call_tool("t")
        r.text.should eq "plain"
        r.raw.has_key?("resultType").should be_false
        r.raw.has_key?("ttlMs").should be_false
      end
    end

    it "protects reserved headers from configuration" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        headers = HTTP::Headers{"Mcp-Method" => "evil", "MCP-Protocol-Version" => "1999-01-01", "X-Custom" => "1"}
        MCP::Client.http(url + "/mcp", headers: headers).call_tool("echo", {"text" => "ok"}).text.should eq "ok"
      end
    end
  end

  describe "legacy HTTP" do
    it "resumes a response stream with Last-Event-ID" do
      call_id = JSON::Any.new(0_i64)
      script = legacy_fake do |ctx, msg, _fake|
        if ctx.request.method == "GET"
          if ctx.request.headers["Last-Event-ID"]? == "e1"
            FakeMCP.sse(ctx, ["id: e2\n" + FakeMCP.event({jsonrpc: "2.0", id: call_id, result: {content: [{type: "text", text: "resumed"}]}})])
          else
            ctx.response.status_code = 405
          end
        else
          call_id = msg.not_nil!["id"]
          # Priming event, then the server closes the stream (polling).
          FakeMCP.sse(ctx, ["id: e1\nretry: 10\ndata: \n\n"])
        end
      end
      with_fake(script) do |url, fake|
        client = MCP::Client.http(url)
        client.call_tool("t").text.should eq "resumed"
        fake.hits.count { |h| h.headers["Last-Event-ID"]? == "e1" }.should be >= 1
      end
    end

    it "reconnects the GET notification stream" do
      gets = 0
      script = legacy_fake do |ctx, _msg, _fake|
        next unless ctx.request.method == "GET"
        gets += 1
        if gets == 1
          FakeMCP.sse(ctx, ["retry: 10\n\n"]) # closes right away
        else
          FakeMCP.sse(ctx, [FakeMCP.event({jsonrpc: "2.0", method: "notifications/tools/list_changed"})])
          sleep 200.milliseconds
        end
      end
      with_fake(script) do |url, _fake|
        client = MCP::Client.http(url)
        received = Channel(String).new(5)
        client.on_notification { |n| received.send(n.method) }
        client.connect
        select
        when m = received.receive then m.should eq "notifications/tools/list_changed"
        when timeout(3.seconds) then fail "GET stream was not reconnected"
        end
        gets.should be >= 2
        client.close
      end
    end

    it "opens the GET stream before sending the next request" do
      script = legacy_fake do |ctx, msg, _fake|
        if ctx.request.method == "GET"
          FakeMCP.sse(ctx, [": open\n\n"])
          sleep 300.milliseconds
        else
          FakeMCP.reply(ctx, msg.not_nil!["id"], text_result("ok"))
        end
      end
      with_fake(script) do |url, fake|
        client = MCP::Client.http(url)
        client.call_tool("t").text.should eq "ok"
        order = fake.hits.map { |h| h.http_method == "GET" ? "GET" : h.message.try(&.["method"]?).try(&.as_s) }
        order.index!("GET").should be < order.index!("tools/call")
      end
    end

    it "re-initializes when the session expired" do
      server = demo_server
      server.protocol_versions = MCP::Protocol::LEGACY_VERSIONS.dup
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        client = MCP::Client.http(url + "/mcp")
        client.connect
        old = client.transport.as(MCP::Client::HTTPTransport).session_id.not_nil!
        server.sessions.delete(old)
        client.call_tool("echo", {"text" => "again"}).text.should eq "again"
        client.transport.as(MCP::Client::HTTPTransport).session_id.should_not eq old
        client.close
      end
    end

    it "sends notifications/cancelled when a legacy request times out" do
      server = demo_server
      server.protocol_versions = MCP::Protocol::LEGACY_VERSIONS.dup
      cancelled = Channel(Nil).new(1)
      server.add_tool(MCP::Protocol::Tool.new("hang", MCP::Schema.new.to_any)) do |_a, ctx|
        300.times do
          if ctx.cancelled?
            cancelled.send(nil)
            break
          end
          sleep 10.milliseconds
        end
        "never"
      end
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        client = MCP::Client.http(url + "/mcp")
        client.connect
        client.timeout = 150.milliseconds
        expect_raises(MCP::Client::TimeoutError) { client.call_tool("hang") }
        select
        when cancelled.receive
        when timeout(2.seconds) then fail "server was not told to cancel"
        end
        client.timeout = 5.seconds
        client.close
      end
    end
  end

  describe "timeouts" do
    it "enforces the total timeout while keep-alives arrive" do
      server = demo_server
      server.keepalive_interval = 20.milliseconds
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        client = MCP::Client.http(url + "/mcp")
        client.connect
        client.timeout = 200.milliseconds
        started = Time.instant
        expect_raises(MCP::Client::TimeoutError) { client.call_tool("sleepy", {"ms" => 3000}) }
        (Time.instant - started).should be < 1.second
      end
    end

    it "never cancels initialize" do
      client_reader, server_writer = IO.pipe
      server_reader, client_writer = IO.pipe
      transport = MCP::Client::StdioTransport.new(client_reader, client_writer)
      client = MCP::Client.new(transport)
      client.timeout = 100.milliseconds
      expect_raises(MCP::Client::TimeoutError) { client.connect(MCP::Protocol::Era::Legacy) }
      client_writer.close
      lines = server_reader.gets_to_end.lines
      lines.size.should eq 1
      JSON.parse(lines.first)["method"].should eq "initialize"
      server_writer.close
    end

    it "falls back to legacy when a stdio server stays silent on the probe" do
      client_reader, server_writer = IO.pipe
      server_reader, client_writer = IO.pipe
      spawn do
        while line = server_reader.gets
          msg = JSON.parse(line)
          next unless msg["method"]? == "initialize"
          server_writer.puts({jsonrpc: "2.0", id: msg["id"], result: FakeMCP::INITIALIZE}.to_json)
        end
      end
      client = MCP::Client.new(MCP::Client::StdioTransport.new(client_reader, client_writer))
      client.probe_timeout = 100.milliseconds
      client.connect
      client.era.should eq MCP::Protocol::Era::Legacy
      client_writer.close
    end
  end

  describe "server requests" do
    it "answers elicitation only where the negotiated version defines it" do
      server = demo_server
      server.protocol_versions = ["2025-03-26"]
      client = MCP::Client.memory(server)
      client.protocol_versions = ["2025-03-26"]
      client.on_elicit { |_p| MCP::Protocol::ElicitResult.accept({"ok" => JSON::Any.new(true)}) }
      expect_raises(MCP::Error) { client.call_tool("confirm") }
      client.close
    end

    it "accepts an empty roots list" do
      server = demo_server
      server.add_tool(MCP::Protocol::Tool.new("roots", MCP::Schema.new.to_any)) { |_a, ctx| ctx.roots.size.to_s }
      [MCP::Protocol::Era::Modern, MCP::Protocol::Era::Legacy].each do |era|
        client = MCP::Client.memory(server)
        client.on_roots { [] of MCP::Protocol::Root }
        client.connect(era)
        client.call_tool("roots").text.should eq "0"
        client.close
      end
    end
  end

  describe "transports" do
    it "reports a missing server command as a transport error" do
      expect_raises(MCP::Client::TransportError, /cannot start/) { MCP::Client.stdio("/nonexistent/mcp-server") }
    end

    it "parses SSE per WHATWG and limits event size" do
      events = [] of MCP::Client::SSEParser::Event
      MCP::Client::SSEParser.each(IO::Memory.new("id: 1\nretry: 50\ndata: a\ndata: b\n\n: comment\n\ndata: tail")) { |e| events << e }
      events.size.should eq 1
      events.first.data.should eq "a\nb"
      events.first.id.should eq "1"
      events.first.retry.should eq 50
      expect_raises(MCP::Client::SSEParser::TooLarge) do
        MCP::Client::SSEParser.each(IO::Memory.new("data: #{"x" * 100}\n\n"), 10) { }
      end
    end
  end
end

describe "stdio process cleanup" do
  it "terminates processes the server started when closing" do
    transport = MCP::Client::StdioTransport.spawn("sh", ["-c", "sleep 300 & sleep 301 & cat > /dev/null"])
    pid = transport.process.not_nil!.pid
    sleep 200.milliseconds
    children = MCP::Client::StdioTransport.descendants(pid)
    children.size.should be >= 2 # the two sleeps (sh execs cat itself)
    transport.close(500.milliseconds)
    sleep 100.milliseconds
    children.none? { |c| Process.exists?(c) }.should be_true
  end

  it "stops a server that ignores stdin EOF" do
    transport = MCP::Client::StdioTransport.spawn("sh", ["-c", "trap '' TERM; sleep 300 & wait"])
    started = Time.instant
    transport.close(200.milliseconds)
    (Time.instant - started).should be < 2.seconds
    transport.process.not_nil!.terminated?.should be_true
  end
end
