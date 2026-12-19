require "./spec_helper"

# Regression cases collected from the TypeScript and Python SDK test suites
# and the official conformance suite.

private def elicit_caps
  {"elicitation" => json({} of String => String)}
end

private def init(wire : Wire, version = LEGACY, caps = {} of String => JSON::Any) : JSON::Any
  params = {"protocolVersion" => json(version), "capabilities" => JSON::Any.new(caps),
            "clientInfo" => json({"name" => "legacy", "version" => "1"})}
  res = wire.call(legacy_request(0, "initialize", params))
  wire.send(MCP::JSONRPC.notification("notifications/initialized"))
  res
end

private def traversal_server : MCP::Server
  MCP::Server.build(name: "files", version: "1") do
    resource_template "files://{name}", name: "file" { |vars, _ctx| "file #{vars["name"]}" }
    resource_template "files://{+rest}", name: "fallback" { |vars, _ctx| "fallback #{vars["rest"]}" }
    resource_template "root://{+path}", name: "path" { |vars, _ctx| "path #{vars["path"]}" }
    resource_template "raw://{name}", name: "raw", allow_unsafe: true { |vars, _ctx| "raw #{vars["name"]}" }
  end
end

describe "server regressions" do
  describe "pagination" do
    it "rejects malformed and negative cursors on every list method" do
      server = demo_server
      server.page_size = 1
      wire = Wire.new(server)
      bad = ["o:-3", "o:abc", "o:", "o:1x", "x:1", "!!!"].map { |c| Base64.urlsafe_encode(c, padding: false) } + ["@@@", ""]
      %w[tools/list resources/list resources/templates/list prompts/list].each do |method|
        bad.each_with_index do |cursor, i|
          wire.call(modern_request(i, method, {"cursor" => json(cursor)}))["error"]["code"].should eq -32602
        end
      end
      wire.close
    end
  end

  describe "resource template path traversal" do
    {
      "files://..%2F..%2Fetc%2Fpasswd",
      "files://a%5Cb",
      "files://..",
      "files://a%00b",
    }.each do |uri|
      it "rejects #{uri} without falling through to other templates" do
        wire = Wire.new(traversal_server)
        err = wire.call(modern_request(1, "resources/read", {"uri" => json(uri)}))["error"]
        err["code"].should eq -32602
        wire.close
      end
    end

    it "allows reserved expansion without dot segments" do
      wire = Wire.new(traversal_server)
      wire.call(modern_request(1, "resources/read", {"uri" => json("root:///etc/hosts")}))["result"]["contents"][0]["text"].should eq "path /etc/hosts"
      wire.call(modern_request(2, "resources/read", {"uri" => json("root:///a/../b")}))["error"]["code"].should eq -32602
      wire.call(modern_request(3, "resources/read", {"uri" => json("files://plain")}))["result"]["contents"][0]["text"].should eq "file plain"
      wire.call(modern_request(4, "resources/read", {"uri" => json("raw://..")}))["result"]["contents"][0]["text"].should eq "raw .."
      wire.close
    end

    it "keeps + in query values and decodes percent escapes" do
      MCP::UriTemplate.new("x://s{?q}").match("x://s?q=a+b%20c").should eq({"q" => "a+b c"})
      MCP::UriTemplate.new("x://{name}").match("x://caf%C3%A9").should eq({"name" => "café"})
    end
  end

  describe "era handling" do
    it "answers an initialize carrying modern _meta with -32601" do
      wire = Wire.new(demo_server)
      params = {"protocolVersion" => json(LEGACY), "capabilities" => json({} of String => String)}
      wire.call(modern_request(1, "initialize", params))["error"]["code"].should eq -32601
      wire.close
    end

    it "locks a stdio connection to the era of its first request" do
      wire = Wire.new(demo_server)
      init(wire)
      wire.call(modern_request(1, "tools/list"))["error"]["code"].should eq -32600
      wire.close

      modern = Wire.new(demo_server)
      modern.call(modern_request(1, "tools/list"))["result"]?.should_not be_nil
      err = init(modern)["error"]
      err["code"].should eq -32022
      modern.close
    end

    it "rejects a second initialize" do
      wire = Wire.new(demo_server)
      init(wire)
      init(wire)["error"]["code"].should eq -32600
      wire.close
    end

    it "answers legacy initialize asking for 2026-07-28 with the latest legacy version" do
      wire = Wire.new(demo_server)
      init(wire, MODERN)["result"]["protocolVersion"].should eq LEGACY
      wire.close
    end

    it "answers unknown methods with -32601 before validating the envelope" do
      wire = Wire.new(demo_server)
      wire.call(legacy_request(1, "no/such/method"))["error"]["code"].should eq -32601
      wire.close
    end

    it "accepts requests without clientInfo and rejects non-string version claims" do
      wire = Wire.new(demo_server)
      meta = json({"io.modelcontextprotocol/protocolVersion" => MODERN, "io.modelcontextprotocol/clientCapabilities" => {} of String => String})
      wire.call(MCP::JSONRPC.request(1_i64, "tools/list", {"_meta" => meta}))["result"]?.should_not be_nil
      bad = json({"io.modelcontextprotocol/protocolVersion" => 2026, "io.modelcontextprotocol/clientCapabilities" => {} of String => String})
      wire.call(MCP::JSONRPC.request(2_i64, "tools/list", {"_meta" => bad}))["error"]["code"].should eq -32602
      wire.close
    end

    it "never puts 2026 vocabulary on a 2025 wire" do
      server = demo_server
      server.cache_ttl = 1.minute
      wire = Wire.new(server)
      init(wire)
      %w[tools/list resources/list prompts/list].each_with_index do |m, i|
        result = wire.call(legacy_request(i + 1, m))["result"].as_h
        (result.keys & %w[resultType ttlMs cacheScope _meta]).should be_empty
      end
      wire.close
    end
  end

  describe "batches on stdio" do
    batch = %([{"jsonrpc":"2.0","id":1,"method":"ping"}])

    it "rejects batches outside 2025-03-26" do
      wire = Wire.new(demo_server)
      wire.send(batch)
      wire.receive["error"]["code"].should eq -32600
      init(wire, "2025-06-18")
      wire.send(batch)
      wire.receive["error"]["code"].should eq -32600
      wire.close
    end

    it "rejects oversized batches and batches with initialize" do
      wire = Wire.new(demo_server)
      init(wire, "2025-03-26")
      wire.send("[" + (1..101).map { |i| %({"jsonrpc":"2.0","id":#{i},"method":"ping"}) }.join(",") + "]")
      wire.receive["error"]["code"].should eq -32600
      wire.send(%([{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}]))
      wire.receive["error"]["code"].should eq -32600
      wire.close
    end
  end

  describe "malformed input" do
    it "echoes the request id when it can be read" do
      wire = Wire.new(demo_server)
      wire.send(%({"jsonrpc":"2.0","id":5,"method":"x","params":[1]}))
      err = wire.receive
      err["id"].should eq 5
      err["error"]["code"].should eq -32600
      wire.send(%({"jsonrpc":"2.0","id":"s","method":7}))
      wire.receive["id"].should eq "s"
      wire.close
    end

    it "rejects oversized stdio messages and keeps serving" do
      in_reader, in_writer = IO.pipe
      out_reader, out_writer = IO.pipe
      spawn { MCP::StdioTransport.new(demo_server, in_reader, out_writer, max_message_size: 1024).run }
      in_writer.puts %({"jsonrpc":"2.0","id":1,"method":"ping","params":{"pad":"#{"x" * 5000}"}})
      JSON.parse(out_reader.gets.not_nil!)["error"]["code"].should eq -32600
      in_writer.puts modern_request(2, "server/discover")
      JSON.parse(out_reader.gets.not_nil!)["id"].should eq 2
      in_writer.close
    end

    it "survives deeply nested JSON" do
      wire = Wire.new(demo_server)
      wire.send(("[" * 5000) + ("]" * 5000))
      wire.receive["error"]["code"].as_i.should be < 0
      wire.call(modern_request(1, "server/discover"))["result"]?.should_not be_nil
      wire.close
    end

    it "echoes string ids unchanged" do
      wire = Wire.new(demo_server)
      wire.call(modern_request("test-123", "server/discover"))["id"].should eq "test-123"
      wire.close
    end
  end

  describe "errors" do
    it "reports handler crashes as -32603 without leaking the message" do
      server = demo_server
      server.add_resource(MCP::Protocol::Resource.new("demo://crash", "crash")) { |_ctx| raise "secret detail" }
      wire = Wire.new(server)
      err = wire.call(modern_request(1, "resources/read", {"uri" => json("demo://crash")}))["error"]
      err["code"].should eq -32603
      err["message"].as_s.should_not contain "secret"
      wire.close
    end
  end

  describe "progress tokens" do
    it "honours token 0 and ignores null or boolean tokens" do
      wire = Wire.new(demo_server)
      {json(0), json(nil), json(true)}.each_with_index do |token, i|
        params = {"name" => json("slow"), "arguments" => json({"steps" => 1}),
                  "_meta" => modern_meta(extra: {"progressToken" => token})}
        wire.send(MCP::JSONRPC.request(i.to_i64 + 1, "tools/call", params))
        first = wire.receive
        if i == 0
          first["method"].should eq "notifications/progress"
          first["params"]["progressToken"].raw.should eq 0_i64
          wire.receive["id"].should eq 1
        else
          first["id"].should eq i + 1
        end
      end
      wire.close
    end
  end

  describe "cancellation" do
    it "cancels only the targeted request and correlates string ids" do
      wire = Wire.new(demo_server)
      wire.send(modern_request(1, "tools/call", {"name" => json("sleepy"), "arguments" => json({"ms" => 2000})}))
      wire.send(modern_request(2, "tools/call", {"name" => json("sleepy"), "arguments" => json({"ms" => 200})}))
      sleep 50.milliseconds
      wire.send(MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json("1")}))
      wire.send(MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(999)}))
      wire.receive["id"].should eq 2
      wire.receive?(500.milliseconds).should be_nil
      wire.call(modern_request(3, "server/discover"))["id"].should eq 3
      wire.close
    end

    it "cancels a timed-out legacy server-to-client request on the client" do
      server = demo_server
      server.input_timeout = 100.milliseconds
      wire = Wire.new(server)
      init(wire, caps: elicit_caps)
      wire.send(legacy_request(1, "tools/call", {"name" => json("confirm")}))
      req = wire.receive
      req["method"].should eq "elicitation/create"
      cancel = wire.receive
      cancel["method"].should eq "notifications/cancelled"
      cancel["params"]["requestId"].should eq req["id"]
      wire.receive["error"]["code"].should eq -32603
      wire.close
    end
  end

  describe "requestState" do
    it "treats null requestState and inputResponses as absent" do
      wire = Wire.new(demo_server)
      params = {"name" => json("confirm"), "requestState" => json(nil), "inputResponses" => json(nil)}
      wire.call(modern_request(1, "tools/call", params, elicit_caps))["result"]["resultType"].should eq "input_required"
      wire.close
    end

    it "is encrypted, expires and reports every failure identically" do
      server = demo_server
      server.request_state_ttl = -1.seconds
      wire = Wire.new(server)
      first = wire.call(modern_request(1, "tools/call", {"name" => json("two_rounds")}, elicit_caps))["result"]
      p2 = {"name" => json("two_rounds"), "requestState" => first["requestState"],
            "inputResponses" => json({"first" => {"action" => "accept", "content" => {"v" => "plaintext-answer"}}})}
      r2 = wire.call(modern_request(2, "tools/call", p2, elicit_caps))
      r2["error"]["message"].should eq "invalid requestState" # expired
      wire.close

      server.request_state_ttl = 1.hour
      wire = Wire.new(server)
      first = wire.call(modern_request(3, "tools/call", {"name" => json("two_rounds")}, elicit_caps))["result"]
      p2 = p2.merge({"requestState" => first["requestState"]})
      second = wire.call(modern_request(4, "tools/call", p2, elicit_caps))["result"]["requestState"].as_s
      Base64.decode_string(second.split('.').first).should_not contain "plaintext-answer"
      bogus = wire.call(modern_request(5, "tools/call", {"name" => json("two_rounds"), "requestState" => json("x.y")}, elicit_caps))
      bogus["error"]["message"].should eq "invalid requestState"
      wire.close
    end

    it "is bound to the server name" do
      secret = "0123456789abcdef0123456789abcdef"
      a = MCP::Server.build(name: "a", version: "1", secret: secret) do
        tool("t") { call { |_x, ctx| ctx.elicit(:k, "?") { boolean :ok }; "done" } }
      end
      b = MCP::Server.build(name: "b", version: "1", secret: secret) do
        tool("t") { call { |_x, ctx| ctx.elicit(:k, "?") { boolean :ok }; "done" } }
      end
      wa = Wire.new(a)
      state = wa.call(modern_request(1, "tools/call", {"name" => json("t")}, elicit_caps))["result"]["requestState"]
      wb = Wire.new(b)
      wb.call(modern_request(2, "tools/call", {"name" => json("t"), "requestState" => state}, elicit_caps))["error"]["code"].should eq -32602
      wa.close
      wb.close
    end

    it "refuses short secrets" do
      expect_raises(ArgumentError, /at least 32 bytes/) { MCP::Server.new("x", "1", secret: "short") }
    end
  end

  describe "subscriptions" do
    it "closes an empty subscription right after the acknowledgement" do
      wire = Wire.new(MCP::Server.build(name: "x", version: "1") { logging false })
      wire.send(modern_request(1, "subscriptions/listen", {"notifications" => json({"toolsListChanged" => true})}))
      ack = wire.receive
      ack["params"]["notifications"].should eq json({} of String => String)
      wire.receive["result"]["_meta"]["io.modelcontextprotocol/subscriptionId"].should eq 1
      wire.close
    end

    it "enforces the subscription limit" do
      server = demo_server
      server.max_subscriptions = 1
      wire = Wire.new(server)
      filter = {"notifications" => json({"toolsListChanged" => true})}
      wire.send(modern_request(1, "subscriptions/listen", filter))
      wire.receive["method"].should eq "notifications/subscriptions/acknowledged"
      err = wire.call(modern_request(2, "subscriptions/listen", filter))["error"]
      err["code"].should eq -32603
      err["message"].as_s.should contain "Subscription limit"
      server.close
      wire.close
    end
  end

  describe "resource data integrity" do
    it "keeps MIME parameters, relative URIs and standard base64 blobs" do
      bytes = Bytes[0xfb, 0xff, 0xfe]
      server = MCP::Server.build(name: "x", version: "1") do
        resource "users/me", name: "me", mime_type: "text/html;profile=mcp-app" { |_ctx| "<p>" }
        resource "bin://b", name: "b", mime_type: "application/octet-stream" { |_ctx| bytes }
      end
      wire = Wire.new(server)
      listed = wire.call(modern_request(1, "resources/list"))["result"]["resources"][0]
      listed["uri"].should eq "users/me"
      listed["mimeType"].should eq "text/html;profile=mcp-app"
      read = wire.call(modern_request(2, "resources/read", {"uri" => json("bin://b")}))["result"]["contents"][0]
      read["blob"].should eq "+//+"
      wire.close
    end
  end

  describe "legacy structured content" do
    it "drops non-object structuredContent on 2025 wires" do
      server = MCP::Server.build(name: "x", version: "1") do
        tool("n") { call { |_a, _c| MCP.structured(42) } }
      end
      wire = Wire.new(server)
      init(wire)
      result = wire.call(legacy_request(1, "tools/call", {"name" => json("n")}))["result"]
      result.as_h.has_key?("structuredContent").should be_false
      result["content"][0]["text"].should eq "42"
      wire.close
      modern = Wire.new(server)
      modern.call(modern_request(1, "tools/call", {"name" => json("n")}))["result"]["structuredContent"].should eq 42
      modern.close
    end
  end

  describe "sessions" do
    it "refuses new sessions when the store is full instead of evicting" do
      store = MCP::Server::SessionStore.new(max_sessions: 1)
      first = store.create.not_nil!
      store.create.should be_nil
      store[first.id.not_nil!]?.should_not be_nil
    end

    it "uses visible ASCII session ids" do
      id = MCP::Server::SessionStore.new.create.not_nil!.id.not_nil!
      id.each_char.all? { |c| '!' <= c <= '~' }.should be_true
    end
  end
end
