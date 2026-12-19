# Fixture server for the official MCP conformance suite
# (https://github.com/modelcontextprotocol/conformance).
#
#   crystal build examples/conformance_server.cr -o bin/conformance_server
#   bin/conformance_server --port 3000 &
#   npx @modelcontextprotocol/conformance server --url http://localhost:3000/mcp
#   npx @modelcontextprotocol/conformance server --url http://localhost:3000/mcp --spec-version 2025-11-25
#
# Tool, resource and prompt names and payloads are the ones the suite's
# scenarios expect.
require "option_parser"
require "../src/mcp"

TEST_IMAGE_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="
TEST_AUDIO_BASE64 = "UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAAB9AAACABAAZGF0YQIAAAA="

port = 3000
OptionParser.parse do |parser|
  parser.on("--port PORT", "port to listen on") { |p| port = p.to_i }
end

def image : MCP::Protocol::ImageContent
  MCP::Protocol::ImageContent.new(TEST_IMAGE_BASE64, "image/png")
end

def name_schema : MCP::Schema
  MCP::Schema.build { string :name, required: true }
end

def text_of(answer : MCP::Protocol::ElicitResult, key : String) : String
  answer[key]?.try(&.as_s?) || ""
end

JSON_SCHEMA_2020_12 = JSON.parse(<<-JSON)
  {"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object",
   "$defs":{"address":{"$anchor":"addressDef","type":"object","properties":{"street":{"type":"string"},"city":{"type":"string"}}}},
   "properties":{"name":{"type":"string"},"address":{"$ref":"#/$defs/address"},"contactMethod":{"type":"string","enum":["phone","email"]},"phone":{"type":"string"},"email":{"type":"string"}},
   "allOf":[{"anyOf":[{"required":["phone"]},{"required":["email"]}]}],
   "if":{"properties":{"contactMethod":{"const":"phone"}},"required":["contactMethod"]},
   "then":{"required":["phone"]},"else":{"required":["email"]},"additionalProperties":false}
  JSON

SEP1034_SCHEMA = JSON.parse(<<-JSON)
  {"type":"object","required":[],"properties":{
    "name":{"type":"string","default":"John Doe"},
    "age":{"type":"integer","default":30},
    "score":{"type":"number","default":95.5},
    "status":{"type":"string","enum":["active","inactive","pending"],"default":"active"},
    "verified":{"type":"boolean","default":true}}}
  JSON

SEP1330_SCHEMA = JSON.parse(<<-JSON)
  {"type":"object","properties":{
    "untitledSingle":{"type":"string","enum":["option1","option2","option3"]},
    "titledSingle":{"type":"string","oneOf":[{"const":"value1","title":"First Option"},{"const":"value2","title":"Second Option"},{"const":"value3","title":"Third Option"}]},
    "legacyEnum":{"type":"string","enum":["opt1","opt2","opt3"],"enumNames":["Option One","Option Two","Option Three"]},
    "untitledMulti":{"type":"array","minItems":1,"maxItems":3,"items":{"type":"string","enum":["option1","option2","option3"]}},
    "titledMulti":{"type":"array","minItems":1,"maxItems":3,"items":{"anyOf":[{"const":"value1","title":"First Choice"},{"const":"value2","title":"Second Choice"},{"const":"value3","title":"Third Choice"}]}}}}
  JSON

server = MCP::Server.build(name: "mcp-cr-conformance", version: MCP::VERSION) do
  cache ttl: 5.minutes, scope: :private

  # --- tools (both eras); test_simple_text must come first -------------
  tool "test_simple_text" do
    description "Returns a simple text response"
    call { |_a, _c| "This is a simple text response for testing." }
  end

  tool "test_image_content" do
    description "Returns an image"
    call { |_a, _c| [image] of MCP::Protocol::Content }
  end

  tool "test_audio_content" do
    description "Returns audio"
    call { |_a, _c| MCP::Protocol::AudioContent.new(TEST_AUDIO_BASE64, "audio/wav") }
  end

  tool "test_embedded_resource" do
    description "Returns an embedded resource"
    call do |_a, _c|
      MCP::Protocol::EmbeddedResource.new(MCP::Protocol::ResourceContents.text(
        "test://embedded-resource", "This is an embedded resource content.", "text/plain"))
    end
  end

  tool "test_multiple_content_types" do
    description "Returns text, image and resource content"
    call do |_a, _c|
      [MCP.text("Multiple content types test:"), image,
       MCP::Protocol::EmbeddedResource.new(MCP::Protocol::ResourceContents.text(
         "test://mixed-content-resource", %({"test":"data","value":123}), "application/json"))] of MCP::Protocol::Content
    end
  end

  tool "test_error_handling" do
    description "Always fails"
    call { |_a, _c| raise "This tool intentionally returns an error for testing" }
  end

  tool "test_tool_with_progress" do
    description "Reports progress"
    call do |_a, ctx|
      [0, 50, 100].each do |p|
        ctx.progress(p, total: 100)
        sleep 50.milliseconds
      end
      "Progress test completed"
    end
  end

  tool "json_schema_2020_12_tool" do
    description "Tool with JSON Schema 2020-12 features"
    input JSON_SCHEMA_2020_12
    call { |_a, _c| "ok" }
  end

  tool "test_header_param" do
    description "Has a parameter mirrored into the Mcp-Param-Region header"
    input { string :region, required: true, header: "Region" }
    call { |args, _c| "region=#{args.string("region")}" }
  end

  # --- legacy-era tools ---------------------------------------------------
  tool "test_tool_with_logging" do
    description "Sends log messages"
    call do |_a, ctx|
      ["Tool execution started", "Tool processing data", "Tool execution completed"].each do |m|
        ctx.log_info(m)
        sleep 50.milliseconds
      end
      "Logging test completed"
    end
  end

  tool "test_sampling" do
    description "Asks the client's LLM"
    input { string :prompt, required: true }
    call do |args, ctx|
      "LLM response: #{ctx.sample(:sample, args.string("prompt"), max_tokens: 100).text}"
    end
  end

  tool "test_elicitation" do
    description "Asks the user"
    input { string :message, required: true }
    call do |args, ctx|
      answer = ctx.elicit(:elicit, args.string("message")) do
        string :username, required: true
        string :email, required: true
      end
      "User response: action=#{answer.action}, content=#{answer.content.to_json}"
    end
  end

  tool "test_elicitation_sep1034_defaults" do
    description "Elicitation with defaults"
    call do |_a, ctx|
      answer = ctx.elicit(:defaults, "Please review your information", SEP1034_SCHEMA)
      "Elicitation completed: action=#{answer.action}, content=#{answer.content.to_json}"
    end
  end

  tool "test_elicitation_sep1330_enums" do
    description "Elicitation with enums"
    call do |_a, ctx|
      answer = ctx.elicit(:enums, "Please choose", SEP1330_SCHEMA)
      "Elicitation completed: action=#{answer.action}, content=#{answer.content.to_json}"
    end
  end

  tool "test_reconnection" do
    description "Closes its SSE stream after the priming event (SSE polling); the result arrives on resume"
    call do |_a, ctx|
      ctx.close_stream
      sleep 100.milliseconds
      "Reconnection test completed"
    end
  end

  # --- modern-era diagnostic tools ---------------------------------------
  tool "test_missing_capability" do
    description "Requires the sampling capability"
    call do |_a, ctx|
      unless ctx.client_capabilities["sampling"]?
        data = JSON.parse(%({"requiredCapabilities":{"sampling":{}}}))
        raise MCP::Error.new(MCP::ErrorCode::MISSING_REQUIRED_CLIENT_CAPABILITY, "Missing required client capability: sampling", data, 400)
      end
      "Success"
    end
  end

  tool "test_streaming_elicitation" do
    description "Streams progress, never requests"
    call do |_a, ctx|
      ctx.progress(1, total: 2)
      ctx.progress(2, total: 2)
      "done"
    end
  end

  tool "test_logging_tool" do
    description "Logs only when a log level was requested"
    call do |_a, ctx|
      ctx.log_info("log message")
      "done"
    end
  end

  tool "test_trigger_tool_change" do
    description "Sends notifications/tools/list_changed"
    call do |_a, ctx|
      ctx.server.notify_tools_changed
      "tools changed"
    end
  end

  tool "test_trigger_prompt_change" do
    description "Sends notifications/prompts/list_changed"
    call do |_a, ctx|
      ctx.server.notify_prompts_changed
      "prompts changed"
    end
  end

  # --- MRTR ---------------------------------------------------------------
  tool "test_input_required_result_elicitation" do
    description "MRTR elicitation"
    call do |_a, ctx|
      answer = ctx.elicit(:user_name, "What is your name?", name_schema)
      "Hello, #{text_of(answer, "name")}!"
    end
  end

  tool "test_input_required_result_sampling" do
    description "MRTR sampling"
    call do |_a, ctx|
      ctx.sample(:capital_question, "What is the capital of France?", max_tokens: 100).text
    end
  end

  tool "test_input_required_result_list_roots" do
    description "MRTR roots"
    call { |_a, ctx| "Found #{ctx.roots(:client_roots).size} root(s)" }
  end

  tool "test_input_required_result_request_state" do
    description "MRTR with request state"
    call do |_a, ctx|
      answer = ctx.elicit(:confirm, "Please confirm") { boolean :ok, required: true }
      answer.accepted? && answer["ok"]?.try(&.as_bool?) ? "state-ok" : "not confirmed"
    end
  end

  tool "test_input_required_result_multiple_inputs" do
    description "MRTR with three inputs"
    call do |_a, ctx|
      answers = ctx.request_inputs do |b|
        b.elicit(:user_name, "What is your name?", name_schema)
        b.sample(:greeting, "Generate a greeting", max_tokens: 50)
        b.roots(:client_roots)
      end
      "#{answers.sample(:greeting).text}, #{text_of(answers.elicit(:user_name), "name")} (#{answers.roots(:client_roots).size} roots)"
    end
  end

  tool "test_input_required_result_multi_round" do
    description "MRTR over two rounds"
    call do |_a, ctx|
      name = text_of(ctx.elicit(:step1, "Step 1: What is your name?", name_schema), "name")
      color = text_of(ctx.elicit(:step2, "Step 2: What is your favorite color?") { string :color, required: true }, "color")
      "#{name} likes #{color}"
    end
  end

  tool "test_input_required_result_tampered_state" do
    description "MRTR with integrity-protected state"
    call do |_a, ctx|
      ctx.elicit(:confirm, "Please confirm") { boolean :ok, required: true }
      "confirmed"
    end
  end

  tool "test_input_required_result_capabilities" do
    description "MRTR that only asks for declared capabilities"
    call do |_a, ctx|
      caps = ctx.client_capabilities
      answers = ctx.request_inputs do |b|
        b.elicit(:elicit_input, "What is your name?", name_schema) if caps["elicitation"]?
        b.sample(:sample_input, "Say hello", max_tokens: 20) if caps["sampling"]?
      end
      "inputs: #{answers.raw.keys.join(",")}"
    end
  end

  # --- resources ----------------------------------------------------------
  resource "test://static-text", name: "static-text", description: "Static text", mime_type: "text/plain" do |_c|
    "This is the content of the static text resource."
  end

  resource "test://static-binary", name: "static-binary", description: "Static binary", mime_type: "image/png" do |_c|
    MCP::Protocol::ResourceContents.new("test://static-binary", blob: TEST_IMAGE_BASE64, mime_type: "image/png")
  end

  resource "test://watched-resource", name: "watched-resource", description: "Subscribable", mime_type: "text/plain" do |_c|
    "watched"
  end

  resource_template "test://template/{id}/data", name: "template", description: "Templated data",
    mime_type: "application/json" do |vars, _c|
    {id: vars["id"], templateTest: true, data: "Data for ID: #{vars["id"]}"}.to_json
  end

  # --- prompts ------------------------------------------------------------
  prompt "test_simple_prompt" do
    description "A simple prompt"
    get { |_a, _c| "This is a simple prompt for testing." }
  end

  prompt "test_prompt_with_arguments" do
    description "A prompt with arguments"
    argument :arg1, required: true
    argument :arg2, required: true
    get { |args, _c| "Prompt with arguments: arg1='#{args["arg1"]}', arg2='#{args["arg2"]}'" }
  end

  prompt "test_prompt_with_embedded_resource" do
    description "A prompt with an embedded resource"
    argument :resourceUri, required: true
    get do |args, _c|
      resource = MCP::Protocol::EmbeddedResource.new(MCP::Protocol::ResourceContents.text(
        args["resourceUri"], "Embedded resource content for testing.", "text/plain"))
      [MCP::Protocol::PromptMessage.new("user", resource), MCP.user_text("Please process the embedded resource above.")]
    end
  end

  prompt "test_prompt_with_image" do
    description "A prompt with an image"
    get { |_a, _c| [MCP::Protocol::PromptMessage.new("user", image), MCP.user_text("Please analyze the image above.")] }
  end

  prompt "test_input_required_result_prompt" do
    description "A prompt that needs input first (MRTR)"
    get do |_a, ctx|
      answer = ctx.elicit(:user_context, "What context should the prompt use?") { string :context, required: true }
      "Use this context: #{text_of(answer, "context")}"
    end
  end

  complete prompt: "test_prompt_with_arguments", argument: "arg1" do |value, _c, _x|
    %w[test testing tested].select(&.starts_with?(value))
  end
end

http = HTTP::Server.new([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler)
address = http.bind_tcp("127.0.0.1", port)
STDERR.puts "conformance server on http://localhost:#{address.port}/mcp"
http.listen
