require "./spec_helper"

class AnnotatedTools
  include MCP::Annotated

  enum Mode
    Soft
    HardReset
  end

  record Limits, cpus : Int32, memory : Int64 do
    include JSON::Serializable
  end

  @[MCP::Tool(description: "Stops a VM", destructive: true, idempotent: true,
    params: {vm: "VM name"}, headers: {vm: "Vm"})]
  def vm_stop(vm : String, force : Bool = false, mode : Mode? = nil, tags : Array(String) = [] of String,
              ctx : MCP::Context? = nil) : String
    "#{vm} force=#{force} mode=#{mode} tags=#{tags.join(",")} principal=#{ctx.try(&.principal)}"
  end

  @[MCP::Tool(name: "vm.resize", title: "Resize")]
  def resize(limits : Limits, ratio : Float64?)
    {cpus: limits.cpus * 2, ratio: ratio}
  end

  @[MCP::Tool(read_only: true)]
  def nothing
  end

  @[MCP::Resource(uri: "vm://{name}/config", name: "vm-config", mime_type: "application/json")]
  def config(name : String, ctx : MCP::Context)
    {name: name}
  end

  @[MCP::Resource(uri: "vm://index", name: "index")]
  def index
    "a,b"
  end

  @[MCP::Prompt(description: "Debug a VM", params: {vm: "VM"})]
  def debug(vm : String, detail : String? = nil)
    "debug #{vm} #{detail}".strip
  end

  def not_exposed
  end
end

describe MCP::Annotated do
  server = MCP::Server.build(name: "a", version: "1") { register AnnotatedTools.new }

  it "derives tool schemas from signatures" do
    tool = server.tools.find!(&.name.==("vm_stop"))
    tool.description.should eq "Stops a VM"
    tool.annotations.not_nil!.destructive.should be_true
    tool.annotations.not_nil!.idempotent.should be_true
    s = tool.input_schema
    s["required"].should eq json(["vm"])
    s["properties"]["vm"].should eq json({"type" => "string", "description" => "VM name", "x-mcp-header" => "Vm"})
    s["properties"]["force"].should eq json({"type" => "boolean", "default" => false})
    s["properties"]["mode"].should eq json({"type" => "string", "enum" => ["soft", "hard_reset"]})
    s["properties"]["tags"].should eq json({"type" => "array", "items" => {"type" => "string"}, "default" => [] of String})
    s["properties"].as_h.has_key?("ctx").should be_false
    server.tools.map(&.name).should eq ["vm_stop", "vm.resize", "nothing"]
    server.tools.find!(&.name.==("nothing")).input_schema.should eq json({"type" => "object", "additionalProperties" => false})
  end

  it "calls annotated tools with converted arguments" do
    client = MCP::Client.memory(server, "alice")
    client.call_tool("vm_stop", {"vm" => "a", "mode" => "hard_reset", "tags" => ["x", "y"]}).text
      .should eq "a force=false mode=HardReset tags=x,y principal=alice"
    r = client.call_tool("vm.resize", {"limits" => {"cpus" => 2, "memory" => 1}})
    r.structured.should eq json({"cpus" => 4, "ratio" => nil})
    client.call_tool("vm_stop", {"vm" => 1}).error?.should be_true
    client.call_tool("vm_stop", {"vm" => "a", "mode" => "bogus"}).error?.should be_true
    client.call_tool("nothing").content.should be_empty
    client.close
  end

  it "registers resources, templates and prompts" do
    client = MCP::Client.memory(server)
    client.read_resource("vm://web/config").first.text.should eq %({"name":"web"})
    client.read_resource("vm://index").first.text.should eq "a,b"
    prompt = client.list_prompts.first
    prompt.arguments.not_nil!.map { |a| {a.name, a.required} }.should eq [{"vm", true}, {"detail", nil}]
    client.get_prompt("debug", {"vm" => "x"}).messages.first.content.as(MCP::Protocol::TextContent).text.should eq "debug x"
    client.close
  end
end

describe "MCP::Server DSL" do
  it "validates definitions" do
    expect_raises(ArgumentError, /no call handler/) { MCP::Server.build(name: "x", version: "1") { tool("t") { } } }
    expect_raises(ArgumentError, /name must be/) do
      MCP::Server.build(name: "x", version: "1") { tool("bad name") { call { |_a, _c| nil } } }
    end
    expect_raises(ArgumentError, /exactly one/) { MCP::Server.build(name: "x", version: "1") { complete(argument: "a") { |_v, _c, _x| nil } } }
    expect_raises(ArgumentError, /cache scope/) { MCP::Server.build(name: "x", version: "1") { cache ttl: 1.second, scope: :shared } }
    expect_raises(ArgumentError, /unsupported protocol/) { MCP::Server.build(name: "x", version: "1") { protocol_versions "1999-01-01" } }
  end

  it "advertises only what is registered or declared" do
    empty = MCP::Server.build(name: "x", version: "1") { logging false }
    empty.capabilities.should be_empty
    declared = MCP::Server.build(name: "x", version: "1") { capability :tools }
    declared.capabilities.keys.should eq ["tools", "logging"]
  end

  it "restricts protocol versions" do
    server = MCP::Server.build(name: "x", version: "1") do
      protocol_versions MODERN
      tool("t") { call { |_a, _c| "ok" } }
    end
    wire = Wire.new(server)
    params = {"protocolVersion" => json(LEGACY), "capabilities" => json({} of String => String)}
    err = wire.call(legacy_request(1, "initialize", params))["error"]
    err["message"].as_s.should contain MODERN
    wire.close
  end

  it "supports icons, meta, titles and outputs" do
    server = MCP::Server.build(name: "x", version: "1", icons: [MCP::Protocol::Icon.new("https://x/i.png", "image/png")]) do
      tool "t" do
        title "T"
        icon "https://x/t.png", mime_type: "image/png", sizes: ["48x48"], theme: "dark"
        meta json({"k" => 1})
        call { |_a, _c| "ok" }
      end
    end
    tool = json(server.tools.first)
    tool["icons"][0]["theme"].should eq "dark"
    tool["_meta"]["k"].should eq 1
    server.info.icons.not_nil!.size.should eq 1
  end
end
