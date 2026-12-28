require "./spec_helper"
require "../src/mcp/prometheus"

private def value(collector, name : String, **labels) : Float64?
  expected = {"server" => "demo"}
  labels.each { |key, label| expected[key.to_s] = label }
  collector.collect.each do |family|
    family.samples.each { |sample| return sample.value if sample.name == name && sample.labels.to_h == expected }
  end
  nil
end

private def eventually(& : -> Bool) : Bool
  200.times do
    return true if yield
    sleep 10.milliseconds
  end
  false
end

private def tool_call(id, name : String, arguments = {} of String => String) : String
  modern_request(id, "tools/call", {"name" => json(name), "arguments" => json(arguments)}, {"elicitation" => json({} of String => String)})
end

describe MCP::PrometheusCollector do
  it "declares all metrics that it exports" do
    collector = MCP::PrometheusCollector.new(demo_server)
    collector.collect.map(&.name).should eq(collector.family_names)
    Prometheus::Registry.new.register(collector)
  end

  it "exports requests, errors and tool calls" do
    server = demo_server
    collector = MCP::PrometheusCollector.new(server)
    wire = Wire.new(server)
    wire.call(modern_request(1, "tools/list"))
    wire.call(tool_call(2, "echo", {"text" => "hi"}))
    wire.call(tool_call(3, "fail"))
    wire.call(tool_call(4, "echo")) # invalid arguments
    wire.call(tool_call(5, "bad_output"))
    wire.call(tool_call(6, "confirm"))
    wire.call(tool_call(7, "unknown-tool"))
    wire.call(modern_request(8, "made/up"))
    wire.close

    value(collector, "mcp_server_requests_total", method: "tools/list", outcome: "ok").should eq(1)
    # A tool that fails is an answer like any other, but not one that breaks its schema.
    value(collector, "mcp_server_requests_total", method: "tools/call", outcome: "ok").should eq(4)
    value(collector, "mcp_server_requests_total", method: "tools/call", outcome: "error").should eq(2)
    value(collector, "mcp_server_requests_total", method: "other", outcome: "error").should eq(1)
    value(collector, "mcp_server_request_errors_total", method: "other", code: "-32601").should eq(1)
    value(collector, "mcp_server_request_errors_total", method: "tools/call", code: "-32602").should eq(1)
    value(collector, "mcp_server_request_errors_total", method: "tools/call", code: "-32603").should eq(1)
    value(collector, "mcp_server_request_duration_seconds_count", method: "tools/call").should eq(6)
    value(collector, "mcp_server_requests_in_flight").should eq(0)

    value(collector, "mcp_server_tool_calls_total", tool: "echo", outcome: "ok").should eq(1)
    value(collector, "mcp_server_tool_calls_total", tool: "echo", outcome: "error").should eq(1)
    value(collector, "mcp_server_tool_calls_total", tool: "fail", outcome: "error").should eq(1)
    value(collector, "mcp_server_tool_calls_total", tool: "bad_output", outcome: "error").should eq(1)
    value(collector, "mcp_server_tool_calls_total", tool: "confirm", outcome: "input_required").should eq(1)
    value(collector, "mcp_server_tool_duration_seconds_count", tool: "echo").should eq(2)
    # Nothing a client made up becomes a label.
    Prometheus::Registry.new.tap(&.register(collector)).gather.each do |family|
      family.samples.each { |sample| sample.labels.each { |(_, label)| {"made/up", "unknown-tool"}.should_not contain(label) } }
    end
  end

  it "exports cancelled calls and those in flight" do
    server = demo_server
    collector = MCP::PrometheusCollector.new(server)
    wire = Wire.new(server)
    wire.send(tool_call(1, "sleepy", {"ms" => 5000}))
    eventually { value(collector, "mcp_server_requests_in_flight") == 1 }.should be_true
    wire.send(MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(1)}))
    eventually { value(collector, "mcp_server_requests_in_flight") == 0 }.should be_true
    wire.close
    value(collector, "mcp_server_requests_total", method: "tools/call", outcome: "cancelled").should eq(1)
    value(collector, "mcp_server_tool_calls_total", tool: "sleepy", outcome: "cancelled").should eq(1)
    value(collector, "mcp_server_request_errors_total", method: "tools/call", code: "-32603").should be_nil
  end

  it "exports subscriptions apart from other requests" do
    server = demo_server
    collector = MCP::PrometheusCollector.new(server)
    wire = Wire.new(server)
    wire.send(modern_request(1, "subscriptions/listen", {"notifications" => json({"toolsListChanged" => true})}))
    eventually { value(collector, "mcp_server_subscriptions") == 1 }.should be_true
    value(collector, "mcp_server_requests_in_flight").should eq(0)
    server.close
    eventually { value(collector, "mcp_server_requests_total", method: "subscriptions/listen", outcome: "ok") == 1 }.should be_true
    wire.close
    value(collector, "mcp_server_subscriptions").should eq(0)
    value(collector, "mcp_server_requests_in_flight").should eq(0)
    value(collector, "mcp_server_request_duration_seconds_count", method: "subscriptions/listen").should be_nil
  end

  it "exports sessions and a failed initialize over HTTP" do
    server = demo_server
    collector = MCP::PrometheusCollector.new(server)
    with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
      headers = HTTP::Headers{"Content-Type" => "application/json"}
      params = {"protocolVersion" => json(LEGACY), "capabilities" => json({} of String => String)}
      HTTP::Client.post("#{url}/mcp", headers, legacy_request(1, "initialize", params)).status_code.should eq(200)
      HTTP::Client.post("#{url}/mcp", headers, legacy_request(2, "initialize")).body.should contain("requires protocolVersion")
    end
    value(collector, "mcp_server_sessions").should eq(1)
    value(collector, "mcp_server_requests_total", method: "initialize", outcome: "ok").should eq(1)
    value(collector, "mcp_server_request_errors_total", method: "initialize", code: "-32602").should eq(1)
  end

  it "exports several servers, each once" do
    server = demo_server
    collector = MCP::PrometheusCollector.new({"a" => server})
    collector.add(demo_server, "b")
    expect_raises(ArgumentError, "already exported") { collector.add(server, "c") }
    expect_raises(ArgumentError, "already exported") { collector.add(demo_server, "a") }
    sessions = collector.collect.find!(&.name.==("mcp_server_sessions"))
    sessions.samples.map(&.labels).should eq([[{"server", "a"}], [{"server", "b"}]])
  end
end

describe "MCP::Server#remove_observer" do
  it "stops telling the observer" do
    server = demo_server
    seen = SeenMethods.new
    server.add_observer(seen)
    wire = Wire.new(server)
    wire.call(modern_request(1, "tools/list"))
    server.remove_observer(seen)
    wire.call(modern_request(2, "prompts/list"))
    wire.close
    seen.methods.should eq(["tools/list"])
  end
end

private class SeenMethods
  include MCP::Server::Observer

  getter methods = [] of String

  def request_finished(method : String, elapsed : Time::Span, outcome : Outcome, error_code : Int32?) : Nil
    methods << method
  end
end
