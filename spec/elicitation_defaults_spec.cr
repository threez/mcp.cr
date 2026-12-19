require "./spec_helper"

DEFAULTS_SCHEMA = JSON.parse(<<-JSON)
  {"type":"object","properties":{
    "name":{"type":"string","default":"John Doe"},
    "age":{"type":"integer","default":30},
    "verified":{"type":"boolean","default":true},
    "nickname":{"type":"string"}}}
  JSON

private def defaults_server : MCP::Server
  MCP::Server.build(name: "d", version: "1") do
    tool "profile" do
      call do |_args, ctx|
        answer = ctx.elicit(:profile, "Your profile", DEFAULTS_SCHEMA)
        "#{answer.action} #{answer.content.to_json}"
      end
    end
  end
end

describe "elicitation applyDefaults" do
  [MCP::Protocol::Era::Modern, MCP::Protocol::Era::Legacy].each do |era|
    it "fills omitted fields with schema defaults (#{era})" do
      client = MCP::Client.memory(defaults_server)
      client.on_elicit(apply_defaults: true) { |_p| MCP::Protocol::ElicitResult.accept({"name" => JSON::Any.new("Ann")}) }
      client.connect(era)
      client.call_tool("profile").text.should eq %(accept {"name":"Ann","age":30,"verified":true})
      client.close
    end
  end

  it "leaves declined answers and clients without the option alone" do
    client = MCP::Client.memory(defaults_server)
    client.on_elicit(apply_defaults: true) { |_p| MCP::Protocol::ElicitResult.decline }
    client.call_tool("profile").text.should eq "decline null"
    client.close

    plain = MCP::Client.memory(defaults_server)
    plain.on_elicit { |_p| MCP::Protocol::ElicitResult.accept }
    plain.call_tool("profile").text.should eq "accept {}"
    plain.close
  end

  it "declares elicitation.form.applyDefaults" do
    client = MCP::Client.new(MCP::Client::MemoryTransport.new(defaults_server))
    client.on_elicit(apply_defaults: true) { |_p| MCP::Protocol::ElicitResult.decline }
    client.capabilities["elicitation"]["form"].should eq json({"applyDefaults" => true})
    client.close
  end
end
