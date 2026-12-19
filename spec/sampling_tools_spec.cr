require "./spec_helper"

WEATHER = MCP::Protocol::Tool.new("weather", MCP::Schema.build { string :city, required: true }.to_any,
  description: "Current weather")

private def msg(role : String, *blocks) : JSON::Any
  json({"role" => role, "content" => blocks.to_a})
end

private def agent_server : MCP::Server
  MCP::Server.build(name: "agent", version: "1") do
    tool "forecast" do
      call do |_args, ctx|
        messages = [msg("user", {type: "text", text: "Weather in Paris?"})]
        first = ctx.request_inputs(&.sample(:s1, messages, max_tokens: 100, tools: [WEATHER], tool_choice: "auto")).sample(:s1)
        use = first.tool_uses.first? || next first.text
        messages << first.raw.as_h.select("role", "content").try { |h| JSON::Any.new(h) }
        messages << msg("user", {type: "tool_result", toolUseId: use["id"].as_s, content: [{type: "text", text: "18C sunny"}]})
        ctx.request_inputs(&.sample(:s2, messages, max_tokens: 100, tools: [WEATHER])).sample(:s2).text
      end
    end

    tool "unbalanced" do
      call do |_args, ctx|
        messages = [msg("assistant", {type: "tool_use", id: "t1", name: "weather", input: {city: "x"}}),
                    msg("user", {type: "text", text: "no result"})]
        ctx.request_inputs(&.sample(:s, messages, max_tokens: 10, tools: [WEATHER])).sample(:s).text
      end
    end

    tool "mixed" do
      call do |_args, ctx|
        messages = [msg("user", {type: "tool_result", toolUseId: "t1", content: [] of String}, {type: "text", text: "and"})]
        ctx.request_inputs(&.sample(:s, messages, max_tokens: 10, tools: [WEATHER])).sample(:s).text
      end
    end
  end
end

private def llm(params : Hash(String, JSON::Any)) : JSON::Any
  params["tools"][0]["name"].should eq "weather"
  last = params["messages"].as_a.last
  if InputBatchHelper.has_result?(last)
    json({"role" => "assistant", "content" => {"type" => "text", "text" => "It is sunny"}, "model" => "m", "stopReason" => "endTurn"})
  else
    json({"role" => "assistant", "content" => [{"type" => "tool_use", "id" => "t1", "name" => "weather", "input" => {"city" => "Paris"}}],
          "model" => "m", "stopReason" => "toolUse"})
  end
end

module InputBatchHelper
  def self.has_result?(message : JSON::Any) : Bool
    MCP::InputBatch.blocks(message).any? { |b| b["type"]? == "tool_result" }
  end
end

describe "sampling with tools" do
  [MCP::Protocol::Era::Modern, MCP::Protocol::Era::Legacy].each do |era|
    it "runs a tool loop through the client's LLM (#{era})" do
      client = MCP::Client.memory(agent_server)
      client.on_sample(tools: true) { |params| llm(params) }
      client.connect(era)
      client.call_tool("forecast").text.should eq "It is sunny"
      client.close
    end
  end

  it "requires the sampling.tools capability" do
    client = MCP::Client.memory(agent_server)
    client.on_sample { |params| llm(params) }
    err = expect_raises(MCP::Error) { client.call_tool("forecast") }
    err.code.should eq -32021
    err.data.not_nil!["requiredCapabilities"]["sampling"]["tools"].should eq json({} of String => String)
    client.close

    legacy = MCP::Client.memory(agent_server)
    legacy.on_sample { |params| llm(params) }
    legacy.connect(MCP::Protocol::Era::Legacy)
    expect_raises(MCP::Error) { legacy.call_tool("forecast") }.code.should eq -32602
    legacy.close
  end

  it "enforces tool_use / tool_result message rules" do
    client = MCP::Client.memory(agent_server)
    client.on_sample(tools: true) { |params| llm(params) }
    client.call_tool("unbalanced").tap(&.error?.should(be_true)).text.should contain "must answer tool_use t1"
    client.call_tool("mixed").tap(&.error?.should(be_true)).text.should contain "must not be mixed"
    client.close
  end

  it "declares sampling.tools only when asked" do
    client = MCP::Client.new(MCP::Client::MemoryTransport.new(agent_server))
    client.on_sample { |_p| json({} of String => String) }
    client.capabilities["sampling"].should eq json({} of String => String)
    client.on_sample(tools: true) { |_p| json({} of String => String) }
    client.capabilities["sampling"].should eq json({"tools" => {} of String => String})
    client.close
  end
end
