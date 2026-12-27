require "./spec_helper"

# Hostile or unlucky input that must be answered, not crash a fiber.

private def http_post(url : String, body : String, headers : HTTP::Headers) : HTTP::Client::Response
  HTTP::Client.post(url + "/mcp", headers: headers, body: body)
end

private def plain_server(&block : HTTP::Server::Context, JSON::Any? ->) : Array(HTTP::Handler)
  handler = ProcHandler.new do |ctx|
    body = ctx.request.body.try(&.gets_to_end)
    block.call(ctx, body && !body.empty? ? (JSON.parse(body) rescue nil) : nil)
    nil
  end
  [handler] of HTTP::Handler
end

private def reply(ctx, id, result) : Nil
  ctx.response.content_type = "application/json"
  ctx.response.print({jsonrpc: "2.0", id: id, result: result}.to_json)
end

describe "robustness" do
  describe "numbers" do
    it "keeps serving stdio after an error code that does not fit 32 bits" do
      wire = Wire.new(demo_server)
      wire.send(%({"jsonrpc":"2.0","id":1,"error":{"code":99999999999,"message":"x"}}))
      wire.receive["error"]["code"].should eq(-32600)
      wire.call(modern_request(2, "tools/list"))["result"]["tools"].as_a.should_not be_empty
      wire.close
    end

    it "compares header values with integers of any size" do
      MCP::HeaderValue.matches?("1", JSON::Any.new(Int64::MIN)).should be_false
      MCP::HeaderValue.matches?("-5", JSON::Any.new(-5_i64)).should be_true
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        headers = mcp_headers("tools/call", "region")
        headers["Mcp-Param-Region"] = "eu"
        headers["Mcp-Param-Shard"] = "1"
        body = modern_request(1, "tools/call", {"name" => json("region"), "arguments" => json({"region" => "eu", "shard" => Int64::MIN})})
        res = http_post(url, body, headers)
        res.status_code.should eq 400
        JSON.parse(res.body)["error"]["code"].should eq(-32020)
      end
    end

    it "treats floats beyond 64 bits as non-integers" do
      MCP::HeaderValue.encode(JSON::Any.new(1e300)).should be_nil
      MCP::Arguments.new({"n" => JSON::Any.new(1e300)}).int?("n").should be_nil
      MCP::Arguments.new({"n" => JSON::Any.new(3.0)}).int?("n").should eq 3
    end

    it "reports a violated limit beyond 64 bits" do
      schema = JSON.parse(%({"type":"number","maximum":1e300}))
      MCP::Schema.validate(schema, JSON::Any.new(1e301)).size.should eq 1
    end

    it "accepts huge ttlMs and total values from a server" do
      handlers = plain_server do |ctx, msg|
        m = msg || next
        case m["method"]?
        when "server/discover"
          reply(ctx, m["id"], {resultType: "complete", supportedVersions: [MODERN], capabilities: {tools: {} of String => String}, ttlMs: 0, cacheScope: "private"})
        when "tools/list"
          reply(ctx, m["id"], {resultType: "complete", tools: [] of String, ttlMs: 1e300, cacheScope: "private"})
        when "resources/list"
          reply(ctx, m["id"], {resultType: "complete", resources: [] of String, ttlMs: Int64::MAX, cacheScope: "private"})
        when "completion/complete"
          reply(ctx, m["id"], {resultType: "complete", completion: {values: ["a"], total: 99_999_999_999}})
        end
      end
      with_http_server(handlers) do |url|
        client = MCP::Client.http(url)
        client.list_tools.should be_empty
        client.list_resources.should be_empty
        client.complete("ref/prompt", "p", "a", "").values.should eq ["a"]
      end
    end
  end

  describe "tool arguments" do
    it "accepts null for a property with a boolean schema" do
      server = MCP::Server.new("s", "1")
      schema = JSON.parse(%({"type":"object","properties":{"any":true}}))
      server.add_tool(MCP::Protocol::Tool.new("t", schema)) { |_args, _ctx| "ok" }
      wire = Wire.new(server)
      params = {"name" => json("t"), "arguments" => json({"any" => nil})}
      wire.call(modern_request(1, "tools/call", params))["result"]["content"][0]["text"].should eq "ok"
      wire.close
    end
  end

  describe "client input" do
    it "rejects malformed roots and sampling answers" do
      caps = JSON.parse(%({"roots":{},"sampling":{}}))
      batch = MCP::InputBatch.new(caps, MCP::Protocol::Era::Modern, MODERN)
      batch.roots(:roots)
      batch.sample(:s, "hi", max_tokens: 1)
      batch.valid_response?("roots", JSON.parse(%({"roots":["str"]}))).should be_false
      batch.valid_response?("roots", JSON.parse(%({"roots":[{"uri":"file:///x"}]}))).should be_true
      batch.valid_response?("s", JSON.parse(%({"role":"assistant","model":"m","content":"text"}))).should be_false
      batch.valid_response?("s", JSON.parse(%({"role":"assistant","model":"m","content":[1]}))).should be_false
      batch.valid_response?("s", JSON.parse(%({"role":"assistant","model":"m","content":{"type":"text","text":"x"}}))).should be_true
    end
  end

  describe "initialization" do
    it "accepts initialize and notifications/initialized sent in one go" do
      wire = Wire.new(demo_server)
      params = {"protocolVersion" => json(LEGACY), "capabilities" => json({} of String => String)}
      wire.send(legacy_request(1, "initialize", params) + "\n" + MCP::JSONRPC.notification("notifications/initialized"))
      wire.receive["result"]["protocolVersion"].should eq LEGACY
      wire.close
    end

    it "does not treat notifications/initialized as a handshake" do
      wire = Wire.new(demo_server)
      wire.send(MCP::JSONRPC.notification("notifications/initialized"))
      wire.call(legacy_request(1, "tools/list"))["error"]["code"].should eq(-32602)
      wire.close
    end

    it "sends the negotiated version with notifications/initialized" do
      versions = [] of String?
      handlers = plain_server do |ctx, msg|
        m = msg || next
        case m["method"]?
        when "initialize"
          reply(ctx, m["id"], {protocolVersion: LEGACY, capabilities: {} of String => String, serverInfo: {name: "f", version: "1"}})
        when "notifications/initialized"
          versions << ctx.request.headers["MCP-Protocol-Version"]?
          ctx.response.status_code = 202
        else
          ctx.response.status_code = 400
        end
      end
      with_http_server(handlers) do |url|
        MCP::Client.http(url).connect
        versions.should eq [LEGACY]
      end
    end
  end

  describe "cancellation" do
    it "does not let anonymous clients cancel each other" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        done = Channel(String).new(1)
        spawn do
          params = {"name" => json("sleepy"), "arguments" => json({"ms" => 300})}
          done.send(http_post(url, modern_request(7, "tools/call", params), mcp_headers("tools/call", "sleepy")).body)
        end
        sleep 100.milliseconds
        note = MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(7)})
        http_post(url, note, mcp_headers("notifications/cancelled")).status_code.should eq 202
        done.receive.should contain "awake"
      end
    end

    it "stops delivery when a legacy subscription is closed" do
      server = demo_server
      server.protocol_versions = [LEGACY]
      client = MCP::Client.memory(server)
      received = [] of String
      sub = client.listen(uris: ["demo://status"]) { |n| received << n.method }
      server.notify_resource_updated("demo://status")
      sleep 50.milliseconds
      sub.close
      server.notify_resource_updated("demo://status")
      sleep 50.milliseconds
      received.size.should eq 1
      client.close
    end
  end

  describe "SSE" do
    it "does not switch a finished response to a stream" do
      response = HTTP::Server::Response.new(IO::Memory.new)
      outbound = MCP::Server::HTTPOutbound.new(response)
      outbound.finish("{}").should be_true
      expect_raises(MCP::Server::Closed) { outbound.start_stream }
      response.headers["Content-Type"].should eq "application/json"
    end
  end

  describe "client transport errors" do
    it "reports a failed TLS handshake as TransportError" do
      with_http_server(plain_server { }) do |url|
        expect_raises(MCP::Client::TransportError) do
          MCP::Client.http(url.sub("http:", "https:")).connect
        end
      end
    end

    it "reports unreachable or malformed authorization servers as TransportError" do
      closed = TCPServer.open("127.0.0.1", 0, &.local_address.port)
      base = ""
      issuer = ""
      handlers = plain_server do |ctx, _msg|
        case ctx.request.path
        when "/prm"
          ctx.response.print({resource: base, authorization_servers: [issuer]}.to_json)
        when "/.well-known/oauth-authorization-server"
          ctx.response.print({issuer: base, code_challenge_methods_supported: ["S256"], registration_endpoint: "#{base}/register"}.to_json)
        when "/register"
          ctx.response.print("not json")
        else
          ctx.response.status_code = 401
          ctx.response.headers["WWW-Authenticate"] = %(Bearer resource_metadata="#{base}/prm")
        end
      end
      with_http_server(handlers) do |url|
        base = url
        ["http://127.0.0.1:#{closed}", url].each do |as_url|
          issuer = as_url
          client = MCP::Client.http(url, auth: MCP::OAuth::Authorizer.new)
          expect_raises(MCP::Client::TransportError, /authorization failed/) { client.connect }
        end
      end
    end
  end

  describe "URI templates" do
    it "matches what it expanded" do
      {
        "x://s{?q}"     => {"q" => "a b+c"},
        "x://s/{+a,b}"  => {"a" => "1/2", "b" => "3"},
        "x://s{#a,b}"   => {"a" => "1", "b" => "2"},
        "x://s/{a,b}/t" => {"a" => "1 1", "b" => "2"},
      }.each do |template, vars|
        t = MCP::UriTemplate.new(template)
        t.match(t.expand(vars)).should eq vars
      end
    end
  end
end
