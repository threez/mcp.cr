require "./spec_helper"

# Records every message the server sends during scripted sessions, one per
# supported revision, so `script/validate_schema.py` can check them against
# the official `schema.json` of that revision. Runs only when
# MCP_CONFORMANCE_OUT is set (see `make conformance`).

RESULT_DEFS = {
  "server/discover"          => "DiscoverResult",
  "initialize"               => "InitializeResult",
  "ping"                     => "EmptyResult",
  "logging/setLevel"         => "EmptyResult",
  "resources/subscribe"      => "EmptyResult",
  "tools/list"               => "ListToolsResult",
  "tools/call"               => "CallToolResult",
  "resources/list"           => "ListResourcesResult",
  "resources/templates/list" => "ListResourceTemplatesResult",
  "resources/read"           => "ReadResourceResult",
  "prompts/list"             => "ListPromptsResult",
  "prompts/get"              => "GetPromptResult",
  "completion/complete"      => "CompleteResult",
  "subscriptions/listen"     => "SubscriptionsListenResult",
}

class Recorder
  @io : IO

  def initialize(@io : IO, @version : String)
    @methods = {} of String => String
  end

  def request(wire : Wire, id : Int32, method : String, params = {} of String => JSON::Any) : JSON::Any
    line = MCP::Protocol.modern?(@version) ? modern_request(id, method, params, caps, @version) : legacy_request(id, method, params)
    send(wire, line, method)
  end

  def send(wire : Wire, line : String, method : String) : JSON::Any
    id = JSON.parse(line)["id"]
    wire.send(line)
    loop do
      msg = wire.receive
      if msg["id"]? == id && (msg["result"]? || msg["error"]?)
        record(msg, method)
        return msg
      end
      record(msg, nil)
      answer(wire, msg) if msg["method"]? && msg["id"]?
    end
  end

  def drain(wire : Wire) : Nil
    while msg = wire.receive?
      record(msg, nil)
    end
  end

  def caps : Hash(String, JSON::Any)
    {"elicitation" => json({} of String => String), "sampling" => json({} of String => String), "roots" => json({} of String => String)}
  end

  # Answers legacy server-to-client requests.
  private def answer(wire : Wire, msg : JSON::Any) : Nil
    result = case msg["method"].as_s
             when "elicitation/create" then json({"action" => "accept", "content" => {"ok" => true}})
             else                           json({} of String => String)
             end
    wire.send({jsonrpc: "2.0", id: msg["id"], result: result}.to_json)
  end

  def record(msg : JSON::Any, method : String?) : Nil
    entry = if msg["error"]?
              {"kind" => "error"}
            elsif method.nil? && msg["result"]?
              {"kind" => "result", "def" => "SubscriptionsListenResult"}
            elsif method
              result = msg["result"]
              defn = result["resultType"]? == "input_required" ? "InputRequiredResult" : RESULT_DEFS[method]
              {"kind" => "result", "def" => defn}
            elsif msg["id"]? && msg["method"]?
              {"kind" => "request"}
            else
              {"kind" => "notification"}
            end
    @io.puts({version: @version, kind: entry["kind"], def: entry["def"]?, message: msg}.to_json)
  end
end

private def scenario(io : IO, version : String) : Nil
  server = demo_server
  server.page_size = 3
  server.add_tool(MCP::Protocol::Tool.new("rich", MCP::Schema.new.to_any)) do |_a, _c|
    MCP::ToolResult.new([MCP.text("t"), MCP::Protocol::ImageContent.from_bytes(Bytes[1], "image/png"),
                         MCP::Protocol::ResourceLink.new("demo://status", "status", mime_type: "application/json"),
                         MCP::Protocol::EmbeddedResource.new(MCP::Protocol::ResourceContents.text("demo://x", "x", "text/plain"))] of MCP::Protocol::Content)
  end
  wire = Wire.new(server)
  r = Recorder.new(io, version)
  modern = MCP::Protocol.modern?(version)
  if modern
    r.request(wire, 1, "server/discover")
  else
    r.request(wire, 1, "initialize", {"protocolVersion" => json(version), "capabilities" => JSON::Any.new(r.caps), "clientInfo" => json({"name" => "c", "version" => "1"})})
    wire.send(MCP::JSONRPC.notification("notifications/initialized"))
    r.request(wire, 2, "ping")
    r.request(wire, 3, "logging/setLevel", {"level" => json("debug")})
  end
  page = r.request(wire, 4, "tools/list")["result"]
  r.request(wire, 5, "tools/list", {"cursor" => page["nextCursor"]})
  r.request(wire, 6, "tools/call", {"name" => json("echo"), "arguments" => json({"text" => "x"})})
  r.request(wire, 7, "tools/call", {"name" => json("add"), "arguments" => json({"a" => 1, "b" => 2})})
  r.request(wire, 8, "tools/call", {"name" => json("fail")})
  r.request(wire, 9, "tools/call", {"name" => json("rich")})
  confirm = r.request(wire, 10, "tools/call", {"name" => json("confirm")})
  if modern
    r.request(wire, 11, "tools/call", {"name" => json("confirm"), "requestState" => confirm["result"]["requestState"],
                                       "inputResponses" => json({"confirm" => {"action" => "accept", "content" => {"ok" => true}}})})
  end
  params = {"name" => json("slow"), "arguments" => json({"steps" => 2})}
  meta = {"progressToken" => json("p")}
  meta["io.modelcontextprotocol/logLevel"] = json("debug") if modern
  if modern
    p = params.merge({"_meta" => modern_meta(r.caps, version, meta)})
    r.send(wire, MCP::JSONRPC.request(12_i64, "tools/call", p), "tools/call")
  else
    r.send(wire, MCP::JSONRPC.request(12_i64, "tools/call", params.merge({"_meta" => JSON::Any.new(meta)})), "tools/call")
  end
  r.request(wire, 13, "resources/list")
  r.request(wire, 14, "resources/templates/list")
  r.request(wire, 15, "resources/read", {"uri" => json("demo://status")})
  r.request(wire, 16, "resources/read", {"uri" => json("demo://nope")})
  r.request(wire, 17, "prompts/list")
  r.request(wire, 18, "prompts/get", {"name" => json("greet"), "arguments" => json({"name" => "x"})})
  r.request(wire, 19, "completion/complete", {"ref" => json({"type" => "ref/prompt", "name" => "greet"}), "argument" => json({"name" => "name", "value" => "a"})})
  r.request(wire, 20, "no/such/method")
  if modern
    r.send(wire, modern_request(21, "tools/list", version: "1900-01-01"), "tools/list")
    wire.send(modern_request(22, "subscriptions/listen", {"notifications" => json({"toolsListChanged" => true, "resourceSubscriptions" => ["demo://status"]})}, r.caps, version))
    sleep 50.milliseconds
    server.notify_tools_changed
    server.notify_resource_updated("demo://status")
    sleep 50.milliseconds
    r.drain(wire)
    server.close
    r.send(wire, modern_request(23, "server/discover", version: version), "server/discover")
  else
    r.request(wire, 22, "resources/subscribe", {"uri" => json("demo://status")})
    server.notify_tools_changed
    server.notify_resource_updated("demo://status")
    sleep 50.milliseconds
    r.drain(wire)
  end
  r.drain(wire)
  wire.close
end

describe "schema conformance recording" do
  if path = ENV["MCP_CONFORMANCE_OUT"]?
    it "records sessions for every revision" do
      File.open(path, "w") do |io|
        ["2026-07-28", "2025-11-25", "2025-06-18"].each { |v| scenario(io, v) }
      end
      File.read_lines(path).size.should be > 50
    end
  end
end
