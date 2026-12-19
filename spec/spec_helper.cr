require "spec"
require "../src/mcp"

# Specs build helper binaries into bin/ (ignored by git).
Dir.mkdir_p("#{__DIR__}/../bin")

MODERN = MCP::Protocol::LATEST
LEGACY = MCP::Protocol::LATEST_LEGACY

# Request `_meta` for a modern request.
def modern_meta(caps = {} of String => JSON::Any, version = MODERN, extra = {} of String => JSON::Any) : JSON::Any
  meta = {
    "io.modelcontextprotocol/protocolVersion"    => JSON::Any.new(version),
    "io.modelcontextprotocol/clientCapabilities" => JSON::Any.new(caps),
    "io.modelcontextprotocol/clientInfo"         => JSON.parse(%({"name":"spec","version":"1"})),
  }
  meta.merge!(extra)
  JSON::Any.new(meta)
end

def json(value) : JSON::Any
  JSON.parse(value.to_json)
end

def modern_request(id, method : String, params = {} of String => JSON::Any, caps = {} of String => JSON::Any, version = MODERN) : String
  p = params.dup
  p["_meta"] = modern_meta(caps, version)
  MCP::JSONRPC.request(id.is_a?(Int32) ? id.to_i64 : id, method, p)
end

def legacy_request(id, method : String, params = {} of String => JSON::Any) : String
  MCP::JSONRPC.request(id.is_a?(Int32) ? id.to_i64 : id, method, params.empty? ? nil : params)
end

# Drives a server over the real stdio transport (pipes) with raw lines.
class Wire
  getter server : MCP::Server
  @out_reader : IO
  @in_writer : IO
  @lines = Channel(String).new(1000)
  @done = Channel(Nil).new

  def initialize(@server : MCP::Server, principal : String? = nil)
    in_reader, @in_writer = IO.pipe
    @out_reader, out_writer = IO.pipe
    spawn do
      MCP::StdioTransport.new(@server, in_reader, out_writer, principal).run
      out_writer.close
      @done.close
    end
    spawn do
      while line = @out_reader.gets(chomp: true)
        @lines.send(line)
      end
    end
  end

  def send(line : String) : Nil
    @in_writer << line << '\n'
    @in_writer.flush
  end

  def receive(timeout = 5.seconds) : JSON::Any
    select
    when line = @lines.receive
      JSON.parse(line)
    when timeout(timeout)
      raise "timeout waiting for server output"
    end
  end

  def receive?(timeout = 200.milliseconds) : JSON::Any?
    select
    when line = @lines.receive
      JSON.parse(line)
    when timeout(timeout)
      nil
    end
  end

  # Sends a request and returns the response with that id (collecting
  # notifications/requests that arrive before it).
  def call(line : String, timeout = 5.seconds) : JSON::Any
    id = JSON.parse(line)["id"]
    send(line)
    loop do
      msg = receive(timeout)
      return msg if msg["id"]? == id && (msg["result"]? || msg["error"]?)
    end
  end

  def close : Nil
    @in_writer.close
    select
    when @done.receive?
    when timeout(5.seconds)
      raise "server did not stop on EOF"
    end
  end
end

# A small server used across specs.
def demo_server(**opts) : MCP::Server
  MCP::Server.build(name: "demo", version: "1.0.0") do
    instructions "demo instructions"

    tool "echo" do
      title "Echo"
      description "Echoes the text"
      annotations read_only: true
      input { string :text, required: true }
      call { |args, _ctx| args.string("text") }
    end

    tool "add" do
      description "Adds two integers"
      input do
        integer :a, required: true
        integer :b, required: true
      end
      output { integer :sum, required: true }
      call { |args, _ctx| MCP.structured({sum: args.int("a") + args.int("b")}) }
    end

    tool "fail" do
      description "Always raises"
      call { |_args, _ctx| raise "boom" }
    end

    tool "bad_output" do
      output { integer :n, required: true }
      call { |_args, _ctx| MCP.structured({n: "not a number"}) }
    end

    tool "region" do
      description "Header mirrored parameter"
      input do
        string :region, required: true, header: "Region"
        integer :shard, header: "Shard"
        string :query
      end
      call { |args, _ctx| args.string("region") }
    end

    tool "confirm" do
      description "Asks for confirmation (MRTR / legacy elicitation)"
      call do |_args, ctx|
        answer = ctx.elicit(:confirm, "Proceed?") { boolean :ok, required: true }
        next MCP.error_result("declined") unless answer.accepted? && answer["ok"].as_bool
        "confirmed"
      end
    end

    tool "two_rounds" do
      description "Needs two sequential inputs"
      call do |_args, ctx|
        first = ctx.elicit(:first, "First?") { string :v, required: true }
        ctx.state["first"] = first["v"]
        second = ctx.elicit(:second, "Second?") { string :v, required: true }
        "#{first["v"].as_s}+#{second["v"].as_s}"
      end
    end

    tool "slow" do
      description "Reports progress and logs, honours cancellation"
      input { integer :steps }
      call do |args, ctx|
        steps = args.int?("steps") || 3
        steps.times do |i|
          ctx.check_cancelled!
          ctx.progress(i + 1, total: steps, message: "step #{i + 1}")
          ctx.log_info({"step" => i + 1})
          sleep 20.milliseconds
        end
        "done"
      end
    end

    tool "sleepy" do
      input { integer :ms, required: true }
      call do |args, ctx|
        deadline = Time.instant + args.int("ms").milliseconds
        while Time.instant < deadline
          ctx.check_cancelled!
          sleep 5.milliseconds
        end
        "awake"
      end
    end

    tool "whoami" do
      call { |_args, ctx| ctx.principal || "anonymous" }
    end

    resource "demo://status", name: "status", mime_type: "application/json" do |_ctx|
      %({"ok":true})
    end

    resource_template "demo://items/{id}", name: "item", mime_type: "text/plain" do |vars, _ctx|
      vars["id"] == "missing" ? nil : "item #{vars["id"]}"
    end

    prompt "greet" do
      description "Greets someone"
      argument :name, required: true
      argument :style
      get { |args, _ctx| "Hello #{args["name"]}#{args["style"]?.try { |s| " (#{s})" }}" }
    end

    complete prompt: "greet", argument: "name" do |value, _context, _ctx|
      %w[alice bob carol].select(&.starts_with?(value))
    end
  end
end

# Starts an HTTP server with *handlers* on an ephemeral port.
def with_http_server(handlers : Array(HTTP::Handler), &)
  server = HTTP::Server.new(handlers)
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield "http://127.0.0.1:#{address.port}"
  ensure
    server.close
  end
end

def mcp_headers(method : String, name : String? = nil, version = MODERN) : HTTP::Headers
  h = HTTP::Headers{
    "Content-Type"         => "application/json",
    "Accept"               => "application/json, text/event-stream",
    "MCP-Protocol-Version" => version,
    "Mcp-Method"           => method,
  }
  h["Mcp-Name"] = name if name
  h
end

# Parses an SSE body into JSON messages.
def sse_messages(body : String) : Array(JSON::Any)
  msgs = [] of JSON::Any
  MCP::Client::SSEParser.each(IO::Memory.new(body)) { |ev| msgs << JSON.parse(ev.data) unless ev.data.empty? }
  msgs
end

# An HTTP::Handler from a block.
class ProcHandler
  include HTTP::Handler

  def initialize(&@block : HTTP::Server::Context -> Nil)
  end

  def call(context)
    @block.call(context)
  end
end
