require "./spec_helper"

private def init(wire : Wire, version = LEGACY, caps = {} of String => JSON::Any) : JSON::Any
  params = {"protocolVersion" => json(version), "capabilities" => JSON::Any.new(caps),
            "clientInfo" => json({"name" => "legacy", "version" => "1"})}
  res = wire.call(legacy_request(0, "initialize", params))
  wire.send(MCP::JSONRPC.notification("notifications/initialized"))
  res
end

describe "MCP::Server (legacy era over stdio)" do
  it "negotiates the version in initialize" do
    wire = Wire.new(demo_server)
    res = init(wire)["result"]
    res["protocolVersion"].should eq LEGACY
    res["serverInfo"]["name"].should eq "demo"
    res["capabilities"]["tools"]["listChanged"].should be_true
    res["capabilities"]["logging"].should eq json({} of String => String)
    res["instructions"].should eq "demo instructions"
    wire.close

    %w[2025-06-18 2025-03-26].each do |v|
      w = Wire.new(demo_server)
      init(w, v)["result"]["protocolVersion"].should eq v
      w.close
    end

    w = Wire.new(demo_server)
    init(w, "2024-11-05")["result"]["protocolVersion"].should eq LEGACY
    w.close
  end

  it "requires initialize before other requests but allows ping" do
    wire = Wire.new(demo_server)
    wire.call(legacy_request(1, "ping"))["result"].should eq json({} of String => String)
    wire.call(legacy_request(2, "tools/list"))["error"]["code"].should eq -32602
    wire.close
  end

  it "serves requests without modern fields" do
    wire = Wire.new(demo_server)
    init(wire)
    list = wire.call(legacy_request(1, "tools/list"))["result"]
    list.as_h.has_key?("resultType").should be_false
    list.as_h.has_key?("ttlMs").should be_false
    list.as_h.has_key?("_meta").should be_false
    call = wire.call(legacy_request(2, "tools/call", {"name" => json("echo"), "arguments" => json({"text" => "x"})}))["result"]
    call["content"][0]["text"].should eq "x"
    call.as_h.has_key?("resultType").should be_false
    wire.call(legacy_request(3, "server/discover"))["error"]["code"].should eq -32601
    wire.close
  end

  it "uses -32002 for unknown resources" do
    wire = Wire.new(demo_server)
    init(wire)
    wire.call(legacy_request(1, "resources/read", {"uri" => json("demo://nope")}))["error"]["code"].should eq -32002
    wire.close
  end

  it "sends real elicitation requests and waits for the answer" do
    wire = Wire.new(demo_server)
    init(wire, caps: {"elicitation" => json({} of String => String)})
    wire.send(legacy_request(1, "tools/call", {"name" => json("confirm")}))
    req = wire.receive
    req["method"].should eq "elicitation/create"
    req["params"]["message"].should eq "Proceed?"
    req["params"]["mode"].should eq "form"
    wire.send({jsonrpc: "2.0", id: req["id"], result: {action: "accept", content: {ok: true}}}.to_json)
    res = wire.receive
    res["id"].should eq 1
    res["result"]["content"][0]["text"].should eq "confirmed"
    wire.close
  end

  it "omits the form mode for 2025-06-18 and rejects missing capabilities" do
    wire = Wire.new(demo_server)
    init(wire, "2025-06-18", {"elicitation" => json({} of String => String)})
    wire.send(legacy_request(1, "tools/call", {"name" => json("confirm")}))
    req = wire.receive
    req["params"].as_h.has_key?("mode").should be_false
    wire.send({jsonrpc: "2.0", id: req["id"], error: {code: -1, message: "user closed"}}.to_json)
    wire.receive["error"]["message"].as_s.should contain "user closed"
    wire.close

    plain = Wire.new(demo_server)
    init(plain)
    plain.call(legacy_request(1, "tools/call", {"name" => json("confirm")}))["error"]["code"].should eq -32602
    plain.close
  end

  it "filters log messages with logging/setLevel" do
    wire = Wire.new(demo_server)
    init(wire)
    wire.call(legacy_request(1, "logging/setLevel", {"level" => json("warning")}))["result"].should eq json({} of String => String)
    wire.send(legacy_request(2, "tools/call", {"name" => json("slow"), "arguments" => json({"steps" => 1})}))
    wire.receive["id"].should eq 2
    wire.call(legacy_request(3, "logging/setLevel", {"level" => json("debug")}))
    wire.send(legacy_request(4, "tools/call", {"name" => json("slow"), "arguments" => json({"steps" => 1})}))
    wire.receive["method"].should eq "notifications/message"
    wire.receive["id"].should eq 4
    wire.call(legacy_request(5, "logging/setLevel", {"level" => json("chatty")}))["error"]["code"].should eq -32602
    wire.close
  end

  it "sends progress for a progress token" do
    wire = Wire.new(demo_server)
    init(wire)
    wire.call(legacy_request(1, "logging/setLevel", {"level" => json("emergency")}))
    params = {"name" => json("slow"), "arguments" => json({"steps" => 2}), "_meta" => json({"progressToken" => 7})}
    wire.send(legacy_request(2, "tools/call", params))
    wire.receive["params"]["progressToken"].should eq 7
    wire.receive["params"]["progress"].should eq 2
    wire.receive["id"].should eq 2
    wire.close
  end

  it "broadcasts list changes and subscribed resource updates" do
    server = demo_server
    wire = Wire.new(server)
    init(wire)
    wire.call(legacy_request(1, "resources/subscribe", {"uri" => json("demo://status")}))
    server.notify_resource_updated("demo://other")
    server.notify_resource_updated("demo://status")
    wire.receive["params"]["uri"].should eq "demo://status"
    server.remove_tool("echo")
    wire.receive["method"].should eq "notifications/tools/list_changed"
    wire.call(legacy_request(2, "resources/unsubscribe", {"uri" => json("demo://status")}))
    server.notify_resource_updated("demo://status")
    wire.receive?.should be_nil
    wire.close
  end

  it "answers JSON-RPC batches (2025-03-26)" do
    wire = Wire.new(demo_server)
    init(wire, "2025-03-26")
    wire.send(%([{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/x"},{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"b"}}}]))
    batch = wire.receive
    batch.as_a.map(&.["id"]).sort_by!(&.as_i).should eq [json(1), json(2)]
    wire.close
  end
end

describe MCP::StdioTransport do
  it "answers parse errors without an id and ignores unknown notifications and responses" do
    wire = Wire.new(demo_server)
    wire.send("{not json")
    err = wire.receive
    err["error"]["code"].should eq -32700
    err.as_h.has_key?("id").should be_false
    wire.send(%({"jsonrpc":"2.0","method":"notifications/unknown"}))
    wire.send(%({"jsonrpc":"2.0","id":"zzz","result":{}}))
    wire.receive?.should be_nil
    wire.close
  end

  it "runs requests concurrently" do
    wire = Wire.new(demo_server)
    wire.send(modern_request(1, "tools/call", {"name" => json("sleepy"), "arguments" => json({"ms" => 300})}))
    wire.send(modern_request(2, "tools/call", {"name" => json("echo"), "arguments" => json({"text" => "fast"})}))
    wire.receive["id"].should eq 2
    wire.receive["id"].should eq 1
    wire.close
  end

  it "stops a request on notifications/cancelled and sends no response" do
    wire = Wire.new(demo_server)
    wire.send(modern_request(1, "tools/call", {"name" => json("sleepy"), "arguments" => json({"ms" => 2000})}))
    sleep 50.milliseconds
    wire.send(MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(1), "reason" => json("user")}))
    wire.receive?(500.milliseconds).should be_nil
    wire.close
  end

  it "returns on EOF" do
    wire = Wire.new(demo_server)
    wire.call(modern_request(1, "server/discover"))
    wire.close
  end
end
