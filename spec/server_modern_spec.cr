require "./spec_helper"

private def elicit_caps
  {"elicitation" => json({"form" => {} of String => String})}
end

describe "MCP::Server (modern era, 2026-07-28)" do
  it "answers server/discover" do
    wire = Wire.new(demo_server)
    res = wire.call(modern_request(1, "server/discover"))["result"]
    res["resultType"].should eq "complete"
    res["supportedVersions"].as_a.map(&.as_s).should eq MCP::Protocol::MODERN_VERSIONS
    res["capabilities"]["tools"]["listChanged"].should be_true
    res["capabilities"]["resources"]["subscribe"].should be_true
    res["capabilities"]["prompts"].as_h.should_not be_nil
    res["capabilities"]["completions"].should eq json({} of String => String)
    res["instructions"].should eq "demo instructions"
    res["ttlMs"].should eq 0
    res["cacheScope"].should eq "private"
    res["_meta"]["io.modelcontextprotocol/serverInfo"]["name"].should eq "demo"
    wire.close
  end

  describe "_meta validation" do
    it "rejects a missing protocol version with -32602" do
      wire = Wire.new(demo_server)
      err = wire.call(legacy_request(1, "tools/list"))["error"]
      err["code"].should eq -32602
      err["message"].as_s.should contain "io.modelcontextprotocol/protocolVersion"
      wire.close
    end

    it "rejects missing client capabilities with -32602" do
      wire = Wire.new(demo_server)
      params = {"_meta" => json({"io.modelcontextprotocol/protocolVersion" => MODERN})}
      wire.call(MCP::JSONRPC.request(1_i64, "tools/list", params))["error"]["code"].should eq -32602
      wire.close
    end

    it "rejects unsupported versions with -32022 listing supported ones" do
      wire = Wire.new(demo_server)
      err = wire.call(modern_request(1, "tools/list", version: "1900-01-01"))["error"]
      err["code"].should eq -32022
      err["data"]["requested"].should eq "1900-01-01"
      err["data"]["supported"].as_a.map(&.as_s).should contain MODERN
      wire.close
    end

    it "rejects an invalid log level with -32602" do
      wire = Wire.new(demo_server)
      params = {"_meta" => modern_meta(extra: {"io.modelcontextprotocol/logLevel" => json("loud")})}
      wire.call(MCP::JSONRPC.request(1_i64, "tools/list", params))["error"]["code"].should eq -32602
      wire.close
    end

    it "treats legacy-only methods as unknown" do
      wire = Wire.new(demo_server)
      %w[ping logging/setLevel resources/subscribe initialize-ish].each_with_index do |m, i|
        wire.call(modern_request(i, m, {"level" => json("info"), "uri" => json("x")}))["error"]["code"].should eq -32601
      end
      wire.close
    end
  end

  describe "tools" do
    it "lists tools in registration order with cache fields" do
      wire = Wire.new(demo_server)
      res = wire.call(modern_request(1, "tools/list"))["result"]
      names = res["tools"].as_a.map(&.["name"].as_s)
      names.first(3).should eq ["echo", "add", "fail"]
      res["tools"][0]["annotations"]["readOnlyHint"].should be_true
      res["tools"][0]["title"].should eq "Echo"
      res["tools"][1]["outputSchema"]["properties"]["sum"]["type"].should eq "integer"
      res["ttlMs"].should eq 0
      res.as_h.has_key?("nextCursor").should be_false
      wire.close
    end

    it "paginates with opaque cursors" do
      server = demo_server
      server.page_size = 4
      wire = Wire.new(server)
      names = [] of String
      cursor = nil
      pages = 0
      loop do
        params = {} of String => JSON::Any
        params["cursor"] = json(cursor) if cursor
        res = wire.call(modern_request(pages, "tools/list", params))["result"]
        names.concat(res["tools"].as_a.map(&.["name"].as_s))
        pages += 1
        cursor = res["nextCursor"]?.try(&.as_s)
        break unless cursor
      end
      names.should eq server.tools.map(&.name)
      pages.should eq (server.tools.size / 4).ceil.to_i
      wire.call(modern_request(99, "tools/list", {"cursor" => json("garbage")}))["error"]["code"].should eq -32602
      wire.close
    end

    it "calls a tool" do
      wire = Wire.new(demo_server)
      res = wire.call(modern_request(1, "tools/call", {"name" => json("echo"), "arguments" => json({"text" => "hi"})}))["result"]
      res["content"].should eq json([{"type" => "text", "text" => "hi"}])
      res["resultType"].should eq "complete"
      res.as_h.has_key?("isError").should be_false
      wire.close
    end

    it "returns structured content with a text mirror" do
      wire = Wire.new(demo_server)
      res = wire.call(modern_request(1, "tools/call", {"name" => json("add"), "arguments" => json({"a" => 2, "b" => 3})}))["result"]
      res["structuredContent"].should eq json({"sum" => 5})
      res["content"][0]["text"].should eq %({"sum":5})
      wire.close
    end

    it "reports unknown tools as protocol errors" do
      wire = Wire.new(demo_server)
      wire.call(modern_request(1, "tools/call", {"name" => json("nope")}))["error"]["code"].should eq -32602
      wire.close
    end

    it "reports invalid arguments and exceptions as isError results" do
      wire = Wire.new(demo_server)
      bad = wire.call(modern_request(1, "tools/call", {"name" => json("add"), "arguments" => json({"a" => "x"})}))["result"]
      bad["isError"].should be_true
      bad["content"][0]["text"].as_s.should contain "missing required property \"b\""
      boom = wire.call(modern_request(2, "tools/call", {"name" => json("fail")}))["result"]
      boom["isError"].should be_true
      boom["content"][0]["text"].should eq "boom"
      wire.close
    end

    it "refuses structured content violating the outputSchema" do
      wire = Wire.new(demo_server)
      err = wire.call(modern_request(1, "tools/call", {"name" => json("bad_output")}))["error"]
      err["code"].should eq -32603
      wire.close
    end

    it "rejects non-object arguments" do
      wire = Wire.new(demo_server)
      wire.call(modern_request(1, "tools/call", {"name" => json("echo"), "arguments" => json([1])}))["error"]["code"].should eq -32602
      wire.close
    end
  end

  describe "progress and logging" do
    it "sends progress only with a token and logs only with a level" do
      wire = Wire.new(demo_server)
      wire.send(modern_request(1, "tools/call", {"name" => json("slow"), "arguments" => json({"steps" => 2})}))
      wire.receive["result"]["content"][0]["text"].should eq "done"

      params = {"name" => json("slow"), "arguments" => json({"steps" => 2}),
                "_meta" => modern_meta(extra: {"progressToken" => json("tok"), "io.modelcontextprotocol/logLevel" => json("info")})}
      wire.send(MCP::JSONRPC.request(2_i64, "tools/call", params))
      msgs = [] of JSON::Any
      loop do
        msg = wire.receive
        msgs << msg
        break if msg["id"]?
      end
      progress = msgs.select { |m| m["method"]? == "notifications/progress" }
      progress.map(&.["params"]["progress"]).should eq [json(1), json(2)]
      progress.first["params"]["progressToken"].should eq "tok"
      progress.first["params"]["total"].should eq 2
      msgs.count { |m| m["method"]? == "notifications/message" }.should eq 2
      msgs.last["result"]["content"][0]["text"].should eq "done"
      wire.close
    end

    it "drops log messages below the requested level" do
      wire = Wire.new(demo_server)
      params = {"name" => json("slow"), "arguments" => json({"steps" => 1}),
                "_meta" => modern_meta(extra: {"io.modelcontextprotocol/logLevel" => json("error")})}
      wire.send(MCP::JSONRPC.request(1_i64, "tools/call", params))
      wire.receive["id"].should eq 1
      wire.close
    end
  end

  describe "MRTR" do
    it "returns input_required and completes on retry" do
      wire = Wire.new(demo_server)
      first = wire.call(modern_request(1, "tools/call", {"name" => json("confirm")}, elicit_caps))["result"]
      first["resultType"].should eq "input_required"
      req = first["inputRequests"]["confirm"]
      req["method"].should eq "elicitation/create"
      req["params"]["message"].should eq "Proceed?"
      req["params"]["requestedSchema"]["properties"]["ok"]["type"].should eq "boolean"
      first.as_h.has_key?("ttlMs").should be_false
      state = first["requestState"].as_s

      retry = {"name" => json("confirm"), "requestState" => json(state),
               "inputResponses" => json({"confirm" => {"action" => "accept", "content" => {"ok" => true}}})}
      wire.call(modern_request(2, "tools/call", retry, elicit_caps))["result"]["content"][0]["text"].should eq "confirmed"

      declined = retry.merge({"inputResponses" => json({"confirm" => {"action" => "decline"}})})
      res = wire.call(modern_request(3, "tools/call", declined, elicit_caps))["result"]
      res["isError"].should be_true
      wire.close
    end

    it "re-asks when the response is invalid" do
      wire = Wire.new(demo_server)
      params = {"name" => json("confirm"), "inputResponses" => json({"confirm" => {"action" => "accept", "content" => {"ok" => "yes"}}})}
      res = wire.call(modern_request(1, "tools/call", params, elicit_caps))["result"]
      res["resultType"].should eq "input_required"
      res["inputRequests"].as_h.keys.should eq ["confirm"]
      wire.close
    end

    it "carries earlier answers through requestState across rounds" do
      wire = Wire.new(demo_server)
      r1 = wire.call(modern_request(1, "tools/call", {"name" => json("two_rounds")}, elicit_caps))["result"]
      r1["inputRequests"].as_h.keys.should eq ["first"]
      p2 = {"name" => json("two_rounds"), "requestState" => r1["requestState"],
            "inputResponses" => json({"first" => {"action" => "accept", "content" => {"v" => "a"}}})}
      r2 = wire.call(modern_request(2, "tools/call", p2, elicit_caps))["result"]
      r2["inputRequests"].as_h.keys.should eq ["second"]
      p3 = {"name" => json("two_rounds"), "requestState" => r2["requestState"],
            "inputResponses" => json({"second" => {"action" => "accept", "content" => {"v" => "b"}}})}
      wire.call(modern_request(3, "tools/call", p3, elicit_caps))["result"]["content"][0]["text"].should eq "a+b"
      wire.close
    end

    it "rejects tampered, foreign or replayed-elsewhere request state" do
      wire = Wire.new(demo_server)
      r1 = wire.call(modern_request(1, "tools/call", {"name" => json("confirm")}, elicit_caps))["result"]
      state = r1["requestState"].as_s
      # Not the last character: some of its bits are unused, so another one can
      # stand for the same signature.
      tampered = state.sub(/\.(.)/) { |_, m| m[1] == "A" ? ".B" : ".A" }
      wire.call(modern_request(2, "tools/call", {"name" => json("confirm"), "requestState" => json(tampered)}, elicit_caps))["error"]["code"].should eq -32602
      # same state, different request (another tool)
      wire.call(modern_request(3, "tools/call", {"name" => json("two_rounds"), "requestState" => json(state)}, elicit_caps))["error"]["code"].should eq -32602
      # same state from another server instance (different secret)
      other = Wire.new(demo_server)
      other.call(modern_request(4, "tools/call", {"name" => json("confirm"), "requestState" => json(state)}, elicit_caps))["error"]["code"].should eq -32602
      other.close
      wire.close
    end

    it "binds request state to the principal" do
      server = demo_server
      alice = Wire.new(server, "alice")
      state = alice.call(modern_request(1, "tools/call", {"name" => json("confirm")}, elicit_caps))["result"]["requestState"]
      mallory = Wire.new(server, "mallory")
      mallory.call(modern_request(2, "tools/call", {"name" => json("confirm"), "requestState" => state}, elicit_caps))["error"]["code"].should eq -32602
      alice.close
      mallory.close
    end

    it "fails with -32021 when the client lacks the capability" do
      wire = Wire.new(demo_server)
      err = wire.call(modern_request(1, "tools/call", {"name" => json("confirm")}))["error"]
      err["code"].should eq -32021
      err["data"]["requiredCapabilities"]["elicitation"].as_h.should_not be_nil
      wire.close
    end
  end

  describe "resources" do
    it "lists resources and templates" do
      wire = Wire.new(demo_server)
      wire.call(modern_request(1, "resources/list"))["result"]["resources"][0]["uri"].should eq "demo://status"
      t = wire.call(modern_request(2, "resources/templates/list"))["result"]
      t["resourceTemplates"][0]["uriTemplate"].should eq "demo://items/{id}"
      t["cacheScope"].should eq "private"
      wire.close
    end

    it "reads concrete and templated resources" do
      wire = Wire.new(demo_server)
      r = wire.call(modern_request(1, "resources/read", {"uri" => json("demo://status")}))["result"]
      r["contents"].should eq json([{"uri" => "demo://status", "mimeType" => "application/json", "text" => %({"ok":true})}])
      r["ttlMs"].should eq 0
      t = wire.call(modern_request(2, "resources/read", {"uri" => json("demo://items/7")}))["result"]
      t["contents"][0]["text"].should eq "item 7"
      wire.close
    end

    it "uses -32602 for unknown resources (never -32002)" do
      wire = Wire.new(demo_server)
      %w[demo://nope demo://items/missing].each_with_index do |uri, i|
        err = wire.call(modern_request(i, "resources/read", {"uri" => json(uri)}))["error"]
        err["code"].should eq -32602
        err["data"]["uri"].should eq uri
      end
      wire.close
    end

    it "applies the cache policy" do
      server = demo_server
      server.cache_ttl = 30.seconds
      server.cache_scope = "public"
      wire = Wire.new(server)
      r = wire.call(modern_request(1, "resources/read", {"uri" => json("demo://status")}))["result"]
      r["ttlMs"].should eq 30_000
      r["cacheScope"].should eq "public"
      wire.close
    end
  end

  describe "prompts and completion" do
    it "gets prompts and validates arguments" do
      wire = Wire.new(demo_server)
      wire.call(modern_request(1, "prompts/list"))["result"]["prompts"][0]["arguments"][0]["required"].should be_true
      res = wire.call(modern_request(2, "prompts/get", {"name" => json("greet"), "arguments" => json({"name" => "Ann", "style" => "warm"})}))["result"]
      res["messages"].should eq json([{"role" => "user", "content" => {"type" => "text", "text" => "Hello Ann (warm)"}}])
      res["description"].should eq "Greets someone"
      wire.call(modern_request(3, "prompts/get", {"name" => json("greet")}))["error"]["code"].should eq -32602
      wire.call(modern_request(4, "prompts/get", {"name" => json("greet"), "arguments" => json({"name" => 1})}))["error"]["code"].should eq -32602
      wire.call(modern_request(5, "prompts/get", {"name" => json("nope")}))["error"]["code"].should eq -32602
      wire.close
    end

    it "completes arguments" do
      wire = Wire.new(demo_server)
      params = {"ref" => json({"type" => "ref/prompt", "name" => "greet"}), "argument" => json({"name" => "name", "value" => "b"})}
      wire.call(modern_request(1, "completion/complete", params))["result"]["completion"]["values"].should eq json(["bob"])
      other = {"ref" => json({"type" => "ref/prompt", "name" => "greet"}), "argument" => json({"name" => "style", "value" => ""})}
      wire.call(modern_request(2, "completion/complete", other))["result"]["completion"]["values"].should eq json([] of String)
      wire.close
    end
  end

  describe "subscriptions/listen" do
    it "acknowledges, delivers only requested notifications and ends gracefully" do
      server = demo_server
      wire = Wire.new(server)
      filter = {"notifications" => json({"toolsListChanged" => true, "resourceSubscriptions" => ["demo://status"]})}
      wire.send(modern_request(9, "subscriptions/listen", filter))
      ack = wire.receive
      ack["method"].should eq "notifications/subscriptions/acknowledged"
      ack["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"].should eq 9
      ack["params"]["notifications"].should eq json({"toolsListChanged" => true, "resourceSubscriptions" => ["demo://status"]})

      server.notify_prompts_changed # not requested
      server.notify_resource_updated("demo://other")
      server.add_tool(MCP::Protocol::Tool.new("new_tool", MCP::Schema.new.to_any)) { |_a, _c| nil }
      changed = wire.receive
      changed["method"].should eq "notifications/tools/list_changed"
      changed["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"].should eq 9

      server.notify_resource_updated("demo://status")
      updated = wire.receive
      updated["method"].should eq "notifications/resources/updated"
      updated["params"]["uri"].should eq "demo://status"

      server.close
      done = wire.receive
      done["id"].should eq 9
      done["result"]["_meta"]["io.modelcontextprotocol/subscriptionId"].should eq 9
      done["result"]["resultType"].should eq "complete"
      wire.receive?.should be_nil
      wire.close
    end

    it "stops on notifications/cancelled without a response" do
      server = demo_server
      wire = Wire.new(server)
      wire.send(modern_request(5, "subscriptions/listen", {"notifications" => json({"toolsListChanged" => true})}))
      wire.receive["method"].should eq "notifications/subscriptions/acknowledged"
      wire.send(MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(5)}))
      sleep 50.milliseconds
      server.subscriptions.size.should eq 0
      wire.receive?.should be_nil
      wire.close
    end
  end
end
