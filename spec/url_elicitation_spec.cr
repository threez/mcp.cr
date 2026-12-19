require "./spec_helper"

private def url_server : MCP::Server
  MCP::Server.build(name: "oauth", version: "1") do
    tool "connect" do
      description "Needs the user to sign in first"
      call do |_args, ctx|
        answer = ctx.url_elicitation("auth-1", "Sign in to Example", "https://example.com/oauth")
        answer.accepted? ? "connected" : MCP.error_result("not connected")
      end
    end
  end
end

private def init(wire : Wire, version : String, caps) : Nil
  params = {"protocolVersion" => json(version), "capabilities" => json(caps), "clientInfo" => json({"name" => "c", "version" => "1"})}
  wire.call(legacy_request(0, "initialize", params))
  wire.send(MCP::JSONRPC.notification("notifications/initialized"))
end

URL_CAPS = {"elicitation" => {"form" => {} of String => String, "url" => {} of String => String}}

describe "URL elicitation required" do
  it "raises -32042 on 2025-11-25 until the elicitation completes" do
    server = url_server
    wire = Wire.new(server)
    init(wire, LEGACY, URL_CAPS)
    err = wire.call(legacy_request(1, "tools/call", {"name" => json("connect")}))["error"]
    err["code"].should eq -32042
    item = err["data"]["elicitations"][0]
    item["mode"].should eq "url"
    item["elicitationId"].should eq "auth-1"
    item["url"].should eq "https://example.com/oauth"

    server.complete_url_elicitation("auth-1")
    note = wire.receive
    note["method"].should eq "notifications/elicitation/complete"
    note["params"]["elicitationId"].should eq "auth-1"
    wire.call(legacy_request(2, "tools/call", {"name" => json("connect")}))["result"]["content"][0]["text"].should eq "connected"
    wire.close
  end

  it "uses MRTR in the modern era and never -32042" do
    wire = Wire.new(url_server)
    caps = {"elicitation" => json(URL_CAPS["elicitation"])}
    res = wire.call(modern_request(1, "tools/call", {"name" => json("connect")}, caps))["result"]
    res["resultType"].should eq "input_required"
    res["inputRequests"]["auth-1"]["params"]["mode"].should eq "url"
    wire.close
  end

  it "is not available before 2025-11-25 or without the url capability" do
    wire = Wire.new(url_server)
    init(wire, "2025-06-18", URL_CAPS)
    wire.call(legacy_request(1, "tools/call", {"name" => json("connect")}))["error"]["code"].should eq -32602
    wire.close
    plain = Wire.new(url_server)
    init(plain, LEGACY, {"elicitation" => {} of String => String})
    plain.call(legacy_request(1, "tools/call", {"name" => json("connect")}))["error"]["code"].should eq -32602
    plain.close
  end

  [MCP::Protocol::Era::Legacy, MCP::Protocol::Era::Modern].each do |era|
    it "is handled transparently by the client (#{era})" do
      server = url_server
      client = MCP::Client.memory(server)
      seen = [] of String
      client.on_elicit do |params|
        seen << params["url"].as_s
        spawn do
          sleep 50.milliseconds
          server.complete_url_elicitation(params["elicitationId"]?.try(&.as_s) || "auth-1")
        end
        MCP::Protocol::ElicitResult.accept
      end
      client.connect(era)
      client.call_tool("connect").text.should eq "connected"
      seen.should eq ["https://example.com/oauth"]
      client.close
    end
  end

  it "gives up when the user declines" do
    client = MCP::Client.memory(url_server)
    client.on_elicit { |_p| MCP::Protocol::ElicitResult.decline }
    client.connect(MCP::Protocol::Era::Legacy)
    err = expect_raises(MCP::Error) { client.call_tool("connect") }
    err.code.should eq -32042
    client.close
  end
end
