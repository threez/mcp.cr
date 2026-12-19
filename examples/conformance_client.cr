# Fixture client for the official MCP conformance suite
# (https://github.com/modelcontextprotocol/conformance).
#
#   crystal build examples/conformance_client.cr -o bin/conformance_client
#   npx @modelcontextprotocol/conformance client --command bin/conformance_client --suite all
#
# The suite runs the command with the server URL as last argument and sets
# MCP_CONFORMANCE_SCENARIO, MCP_CONFORMANCE_PROTOCOL_VERSION and
# MCP_CONFORMANCE_CONTEXT.
require "../src/mcp"

url = ARGV.last? || abort "usage: conformance_client <url>"
scenario = ENV["MCP_CONFORMANCE_SCENARIO"]? || ""
version = ENV["MCP_CONFORMANCE_PROTOCOL_VERSION"]?
context = JSON.parse(ENV["MCP_CONFORMANCE_CONTEXT"]? || "{}")

# OAuth for the auth/* scenarios: the mock authorization server approves
# without interaction, so the headless user agent reads the redirect.
auth = MCP::OAuth::Authorizer.new(redirect_uri: "http://localhost:3000/callback",
  client_name: "mcp-cr-conformance-client",
  client_metadata_url: "https://conformance-test.local/client-metadata.json")
if (id = context["client_id"]?.try(&.as_s?)) && (issuer = context["issuer"]?.try(&.as_s?))
  auth.pre_register(id, context["client_secret"]?.try(&.as_s?), issuer: issuer)
end

client = MCP::Client.http(url, auth: auth)
client.client_info = MCP::Protocol::Implementation.new("mcp-cr-conformance-client", MCP::VERSION)
client.protocol_versions = [version] if version && MCP::Protocol.supported?(version)
client.on_elicit do |params|
  content = {} of String => JSON::Any
  schema = params["requestedSchema"]?.try(&.["properties"]?).try(&.as_h?) || {} of String => JSON::Any
  schema.each do |name, prop|
    content[name] = prop["default"]? || case prop["type"]?.try(&.as_s?)
    when "boolean"           then JSON::Any.new(true)
    when "integer", "number" then JSON::Any.new(1_i64)
    else                          JSON::Any.new("conformance")
    end
  end
  content["confirmed"] = JSON::Any.new(true) if params["message"]?.try(&.as_s?).try(&.downcase.includes?("confirm"))
  MCP::Protocol::ElicitResult.accept(content)
end
client.on_sample do |_params|
  JSON.parse(%({"role":"assistant","content":{"type":"text","text":"Paris"},"model":"conformance-model","stopReason":"endTurn"}))
end
client.on_roots { [MCP::Protocol::Root.new("file:///tmp/conformance", "conformance")] }

if scenario == "elicitation-sep1034-client-defaults"
  # Answer with an empty form; the client fills in the schema defaults. Set
  # before connecting so `initialize` declares the capability.
  client.on_elicit(apply_defaults: true) { |_p| MCP::Protocol::ElicitResult.accept }
end

def args_of(any : JSON::Any?) : Hash(String, JSON::Any)
  any.try(&.as_h?) || {} of String => JSON::Any
end

begin
  client.connect
  case scenario
  when "tools_call"
    client.call_tool("add_numbers", {"a" => 5, "b" => 3})
  when "sep-2322-client-request-state"
    tools = client.list_tools.map(&.name)
    if tools.includes?("test_mrtr_echo_state")
      client.on_elicit do |_p|
        client.call_tool("test_mrtr_unrelated") if tools.includes?("test_mrtr_unrelated")
        MCP::Protocol::ElicitResult.accept({"confirmed" => JSON::Any.new(true)})
      end
      client.call_tool("test_mrtr_echo_state")
    end
    {"test_mrtr_no_state", "test_mrtr_no_result_type"}.each { |t| client.call_tool(t) if tools.includes?(t) }
  when "http-standard-headers"
    client.list_tools.each { |t| client.call_tool(t.name) rescue nil }
    client.list_resources.each { |r| client.read_resource(r.uri) rescue nil }
    client.list_prompts.each { |p| client.get_prompt(p.name) rescue nil }
  when "http-custom-headers"
    client.list_tools
    context["toolCalls"]?.try(&.as_a?).try &.each do |call|
      client.call_tool(call["name"].as_s, args_of(call["arguments"]?)) rescue nil
    end
  when "http-invalid-tool-headers"
    client.list_tools.each { |t| client.call_tool(t.name) if t.name == "valid_tool" }
  when "json-schema-2020-12-preservation"
    if tool = client.list_tools.find(&.name.==("json_schema_2020_12_tool"))
      client.call_tool("json_schema_echo", {"schema" => tool.input_schema})
    end
  when "elicitation-sep1034-client-defaults"
    client.call_tool("test_client_elicitation_defaults")
  when "sse-retry"
    client.call_tool("test_reconnection")
  when .starts_with?("auth/")
    client.list_tools
    client.call_tool("test-tool") unless scenario == "auth/pre-registration"
  else
    client.list_tools if client.server_capabilities["tools"]?
  end
rescue ex
  STDERR.puts "#{scenario}: #{ex.class}: #{ex.message}"
  exit 1
ensure
  client.close
end
