require "./spec_helper"

private def headers(session : String? = nil, version = LEGACY) : HTTP::Headers
  h = HTTP::Headers{"Content-Type" => "application/json", "Accept" => "application/json, text/event-stream",
                    "MCP-Protocol-Version" => version}
  h["Mcp-Session-Id"] = session if session
  h
end

private def init(url, version = LEGACY) : String
  params = {"protocolVersion" => json(version), "capabilities" => json({} of String => String), "clientInfo" => json({"name" => "c", "version" => "1"})}
  res = HTTP::Client.post(url, headers: headers(nil, version).tap(&.delete("MCP-Protocol-Version")), body: legacy_request(1, "initialize", params))
  sid = res.headers["Mcp-Session-Id"]
  HTTP::Client.post(url, headers: headers(sid, version), body: MCP::JSONRPC.notification("notifications/initialized"))
  sid
end

private def events(body : String) : Array(MCP::Client::SSEParser::Event)
  list = [] of MCP::Client::SSEParser::Event
  MCP::Client::SSEParser.each(IO::Memory.new(body)) { |e| list << e }
  list
end

private def resumable_server : MCP::Server
  server = demo_server
  server.add_tool(MCP::Protocol::Tool.new("poll", MCP::Schema.new.to_any)) do |_a, ctx|
    ctx.close_stream
    ctx.progress(1, total: 2) if ctx.progress_token
    sleep 100.milliseconds
    "polled"
  end
  server.add_tool(MCP::Protocol::Tool.new("steps", MCP::Schema.new.to_any)) do |_a, ctx|
    3.times do |i|
      ctx.progress(i + 1, total: 3)
      sleep 60.milliseconds
    end
    "stepped"
  end
  server
end

describe "SSE resumability (legacy sessions)" do
  it "primes 2025-11-25 streams and gives every event an id" do
    with_http_server([MCP::HTTPHandler.new(resumable_server, path: "/mcp", retry_interval: 250.milliseconds)] of HTTP::Handler) do |base|
      url = base + "/mcp"
      sid = init(url)
      params = {"name" => json("steps"), "_meta" => json({"progressToken" => 1})}
      res = HTTP::Client.post(url, headers: headers(sid), body: legacy_request(2, "tools/call", params))
      list = events(res.body)
      list.first.data.should eq ""
      list.first.retry.should eq 250
      list.first.id.not_nil!.should end_with "_0"
      list.skip(1).all? { |e| !e.id.nil? }.should be_true
      JSON.parse(list.last.data)["result"]["content"][0]["text"].should eq "stepped"
    end
  end

  it "does not prime 2025-06-18 streams" do
    with_http_server([MCP::HTTPHandler.new(resumable_server, path: "/mcp")] of HTTP::Handler) do |base|
      url = base + "/mcp"
      sid = init(url, "2025-06-18")
      params = {"name" => json("steps"), "_meta" => json({"progressToken" => 1})}
      list = events(HTTP::Client.post(url, headers: headers(sid, "2025-06-18"), body: legacy_request(2, "tools/call", params)).body)
      list.first.data.should_not eq ""
      list.all? { |e| !e.id.nil? }.should be_true
    end
  end

  it "lets a handler close its stream and delivers the result on resume (polling)" do
    with_http_server([MCP::HTTPHandler.new(resumable_server, path: "/mcp")] of HTTP::Handler) do |base|
      url = base + "/mcp"
      sid = init(url)
      first = events(HTTP::Client.post(url, headers: headers(sid), body: legacy_request(2, "tools/call", {"name" => json("poll")})).body)
      first.size.should eq 1
      last_id = first.first.id.not_nil!
      h = HTTP::Headers{"Accept" => "text/event-stream", "Mcp-Session-Id" => sid, "Last-Event-ID" => last_id}
      replayed = events(HTTP::Client.get(url, headers: h).body)
      JSON.parse(replayed.last.data)["result"]["content"][0]["text"].should eq "polled"
    end
  end

  it "resumes after a dropped connection without replaying seen events" do
    with_http_server([MCP::HTTPHandler.new(resumable_server, path: "/mcp")] of HTTP::Handler) do |base|
      url = base + "/mcp"
      sid = init(url)
      seen = nil
      client = HTTP::Client.new(URI.parse(base))
      params = {"name" => json("steps"), "_meta" => json({"progressToken" => 1})}
      client.post("/mcp", headers: headers(sid), body: legacy_request(2, "tools/call", params)) do |res|
        MCP::Client::SSEParser.each(res.body_io) do |e|
          seen = e
          break unless e.data.empty?
        end
      end
      client.close
      first = seen.not_nil!
      JSON.parse(first.data)["params"]["progress"].should eq 1
      h = HTTP::Headers{"Accept" => "text/event-stream", "Mcp-Session-Id" => sid, "Last-Event-ID" => first.id.not_nil!}
      rest = events(HTTP::Client.get(url, headers: h).body).reject(&.data.empty?)
      rest.map { |e| JSON.parse(e.data)["params"]?.try(&.["progress"]) || "result" }.should eq [json(2), json(3), "result"]
    end
  end

  it "never replays another session's stream" do
    server = resumable_server
    server.keepalive_interval = 50.milliseconds
    with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |base|
      url = base + "/mcp"
      alice = init(url)
      bob = init(url)
      first = events(HTTP::Client.post(url, headers: headers(alice), body: legacy_request(2, "tools/call", {"name" => json("poll")})).body)
      got = Channel(String).new(5)
      spawn do
        h = HTTP::Headers{"Accept" => "text/event-stream", "Mcp-Session-Id" => bob, "Last-Event-ID" => first.first.id.not_nil!}
        HTTP::Client.get(url, headers: h) do |res|
          MCP::Client::SSEParser.each(res.body_io) { |e| got.send(e.data) unless e.data.empty? }
        end
      rescue IO::Error
      end
      select
      when data = got.receive then fail "foreign replay leaked: #{data}"
      when timeout(400.milliseconds)
      end
      HTTP::Client.delete(url, headers: HTTP::Headers{"Mcp-Session-Id" => bob})
    end
  end

  it "is used transparently by the client" do
    server = resumable_server
    server.protocol_versions = MCP::Protocol::LEGACY_VERSIONS.dup
    with_http_server([MCP::HTTPHandler.new(server, path: "/mcp", retry_interval: 20.milliseconds)] of HTTP::Handler) do |base|
      client = MCP::Client.http(base + "/mcp")
      client.call_tool("poll").text.should eq "polled"
      client.close
    end
  end

  it "keeps modern responses free of ids and priming" do
    with_http_server([MCP::HTTPHandler.new(resumable_server, path: "/mcp")] of HTTP::Handler) do |base|
      params = {"name" => json("steps"), "_meta" => modern_meta(extra: {"progressToken" => json(1)})}
      res = HTTP::Client.post(base + "/mcp", headers: mcp_headers("tools/call", "steps"), body: MCP::JSONRPC.request(1_i64, "tools/call", params))
      events(res.body).all?(&.id.nil?).should be_true
    end
  end
end
