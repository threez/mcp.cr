require "./spec_helper"

# HTTP regression cases collected from the TypeScript and Python SDK test
# suites and the official conformance suite.

private def raw_post(url : String, body : String, headers : HTTP::Headers) : HTTP::Client::Response
  HTTP::Client.post(url + "/mcp", headers: headers, body: body)
end

private def legacy_headers(session : String? = nil, version : String? = LEGACY) : HTTP::Headers
  h = HTTP::Headers{"Content-Type" => "application/json", "Accept" => "application/json, text/event-stream"}
  h["MCP-Protocol-Version"] = version if version
  h["Mcp-Session-Id"] = session if session
  h
end

private def legacy_init(url, version = LEGACY, caps = {} of String => JSON::Any) : String
  params = {"protocolVersion" => json(version), "capabilities" => JSON::Any.new(caps), "clientInfo" => json({"name" => "l", "version" => "1"})}
  res = raw_post(url, legacy_request(1, "initialize", params), legacy_headers(version: nil))
  id = res.headers["Mcp-Session-Id"]
  raw_post(url, MCP::JSONRPC.notification("notifications/initialized"), legacy_headers(id, version))
  id
end

# Sends a raw HTTP/1.1 request with full control over headers (HTTP::Client
# always writes its own Host header).
private def raw_http(url : String, request : String) : String
  uri = URI.parse(url)
  socket = TCPSocket.new(uri.host.not_nil!, uri.port.not_nil!)
  socket << request
  socket.flush
  response = socket.gets_to_end
  socket.close
  response
end

describe "HTTP regressions" do
  describe "DNS rebinding protection" do
    it "rejects foreign Host headers even when Origin matches them" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        port = URI.parse(url).port
        body = modern_request(1, "tools/list")
        evil = "POST /mcp HTTP/1.1\r\nHost: evil.example.com:#{port}\r\nOrigin: http://evil.example.com:#{port}\r\n" \
               "Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\n" \
               "MCP-Protocol-Version: #{MODERN}\r\nMcp-Method: tools/list\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
        raw_http(url, evil).should start_with "HTTP/1.1 403"
        good = evil.gsub("evil.example.com", "localhost")
        raw_http(url, good).should start_with "HTTP/1.1 200"
        twice = "GET /mcp HTTP/1.1\r\nHost: localhost:#{port}\r\nHost: evil.example.com\r\nConnection: close\r\n\r\n"
        raw_http(url, twice).should start_with "HTTP/1.1 400"
      end
    end

    it "rejects null, lookalike and non-http origins" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        port = URI.parse(url).port
        ["null", "http://localhost.evil.com:#{port}", "http://127.0.0.1.evil.com", "chrome-extension://abc", "::bad::"].each do |origin|
          h = mcp_headers("tools/list")
          h["Origin"] = origin
          raw_post(url, modern_request(1, "tools/list"), h).status_code.should eq 403
        end
        h = mcp_headers("tools/list")
        h["Origin"] = "http://localhost:#{port}"
        raw_post(url, modern_request(1, "tools/list"), h).status_code.should eq 200
      end
    end

    it "accepts configured public hosts and can be disabled" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp", allowed_hosts: ["mcp.example.com"])] of HTTP::Handler) do |url|
        raw_post(url, modern_request(1, "tools/list"), mcp_headers("tools/list")).status_code.should eq 403
        port = URI.parse(url).port
        body = modern_request(1, "tools/list")
        req = "POST /mcp HTTP/1.1\r\nHost: mcp.example.com\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\n" \
              "MCP-Protocol-Version: #{MODERN}\r\nMcp-Method: tools/list\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
        raw_http(url, req).should start_with "HTTP/1.1 200"
        port.should_not be_nil
      end
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp", allowed_hosts: ["*"])] of HTTP::Handler) do |url|
        raw_post(url, modern_request(1, "tools/list"), mcp_headers("tools/list")).status_code.should eq 200
      end
    end
  end

  describe "requests" do
    it "rejects oversized bodies by Content-Length before reading" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp", max_body_size: 100)] of HTTP::Handler) do |url|
        port = URI.parse(url).port
        req = "POST /mcp HTTP/1.1\r\nHost: localhost:#{port}\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\n" \
              "Content-Length: 100000\r\nConnection: close\r\n\r\n{}"
        raw_http(url, req).should start_with "HTTP/1.1 413"
      end
    end

    it "handles Content-Type parameters strictly" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        h = mcp_headers("tools/list")
        h["Content-Type"] = "application/json; charset=utf-8"
        raw_post(url, modern_request(1, "tools/list"), h).status_code.should eq 200
        h["Content-Type"] = "text/plain;x=application/json"
        raw_post(url, modern_request(1, "tools/list"), h).status_code.should eq 415
      end
    end

    it "echoes the request id on parse-level errors" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        res = raw_post(url, %({"jsonrpc":"2.0","id":9,"method":"tools/list","params":[]}), mcp_headers("tools/list"))
        res.status_code.should eq 400
        JSON.parse(res.body)["id"].should eq 9
      end
    end

    it "trims whitespace around headers and matches header names case-insensitively" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        h = HTTP::Headers{"content-type" => "application/json", "accept" => "application/json, text/event-stream",
                          "mcp-protocol-version" => MODERN, "MCP-METHOD" => "tools/call", "mcp-name" => "  echo\t"}
        res = raw_post(url, modern_request(1, "tools/call", {"name" => json("echo"), "arguments" => json({"text" => "x"})}), h)
        res.status_code.should eq 200
      end
    end

    it "reports internal errors in-band with HTTP 200" do
      server = demo_server
      server.add_resource(MCP::Protocol::Resource.new("demo://crash", "crash")) { |_ctx| raise "boom" }
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        res = raw_post(url, modern_request(1, "resources/read", {"uri" => json("demo://crash")}), mcp_headers("resources/read", "demo://crash"))
        res.status_code.should eq 200
        JSON.parse(res.body)["error"]["code"].should eq -32603
      end
    end

    it "answers a modern initialize with 404 and no session" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        params = {"protocolVersion" => json(LEGACY), "capabilities" => json({} of String => String)}
        res = raw_post(url, modern_request(1, "initialize", params), mcp_headers("initialize"))
        res.status_code.should eq 404
        res.headers["Mcp-Session-Id"]?.should be_nil
        JSON.parse(res.body)["error"]["code"].should eq -32601
      end
    end

    it "validates modern notifications and rejects responses on the modern path" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        note = MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(1)})
        raw_post(url, note, mcp_headers("notifications/cancelled")).status_code.should eq 202
        raw_post(url, note, mcp_headers("notifications/other")).status_code.should eq 400
        raw_post(url, note, mcp_headers("notifications/cancelled", version: "2099-01-01")).status_code.should eq 400
        raw_post(url, %({"jsonrpc":"2.0","id":1,"result":{}}), mcp_headers("x")).status_code.should eq 400
      end
    end
  end

  describe "legacy sessions" do
    it "rejects initialize on an existing session" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url)
        params = {"protocolVersion" => json(LEGACY), "capabilities" => json({} of String => String)}
        raw_post(url, legacy_request(2, "initialize", params), legacy_headers(sid)).status_code.should eq 400
        raw_post(url, legacy_request(3, "initialize", params), legacy_headers("gone")).status_code.should eq 404
      end
    end

    it "accepts batches only on 2025-03-26 sessions, capped, without initialize" do
      with_http_server([MCP::HTTPHandler.new(demo_server, path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url, "2025-06-18")
        raw_post(url, "[#{legacy_request(2, "ping")}]", legacy_headers(sid, "2025-06-18")).status_code.should eq 400
        old = legacy_init(url, "2025-03-26")
        raw_post(url, "[#{legacy_request(2, "ping")}]", legacy_headers(old, "2025-03-26")).status_code.should eq 200
        big = "[" + (1..101).map { |i| legacy_request(i, "ping") }.join(",") + "]"
        raw_post(url, big, legacy_headers(old, "2025-03-26")).status_code.should eq 400
        with_init = %([{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}])
        raw_post(url, with_init, legacy_headers(old, "2025-03-26")).status_code.should eq 400
      end
    end

    it "does not treat a legacy disconnect as cancellation, but honours notifications/cancelled" do
      server = demo_server
      server.keepalive_interval = 20.milliseconds
      finished = Channel(String).new(10)
      server.add_tool(MCP::Protocol::Tool.new("work", MCP::Schema.build { integer :ms, required: true }.to_any)) do |args, ctx|
        deadline = Time.instant + args.int("ms").milliseconds
        while Time.instant < deadline
          if ctx.cancelled?
            finished.send("cancelled")
            raise MCP::Cancelled.new
          end
          sleep 5.milliseconds
        end
        finished.send("completed")
        "done"
      end
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url)
        client = HTTP::Client.new(URI.parse(url))
        spawn do
          client.post("/mcp", headers: legacy_headers(sid), body: legacy_request(7, "tools/call", {"name" => json("work"), "arguments" => json({"ms" => 300})})) do |res|
            res.body_io.gets_to_end
          end
        rescue IO::Error
        end
        sleep 60.milliseconds
        client.close
        finished.receive.should eq "completed"

        spawn do
          raw_post(url, legacy_request(8, "tools/call", {"name" => json("work"), "arguments" => json({"ms" => 3000})}), legacy_headers(sid))
        rescue IO::Error
        end
        sleep 60.milliseconds
        note = MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(8)})
        raw_post(url, note, legacy_headers(sid)).status_code.should eq 202
        select
        when v = finished.receive then v.should eq "cancelled"
        when timeout(2.seconds) then fail "not cancelled"
        end
      end
    end

    it "aborts in-flight requests when the session is deleted" do
      server = demo_server
      cancelled = Channel(Nil).new(1)
      server.add_tool(MCP::Protocol::Tool.new("hang", MCP::Schema.new.to_any)) do |_a, ctx|
        300.times do
          if ctx.cancelled?
            cancelled.send(nil)
            break
          end
          sleep 10.milliseconds
        end
        "never"
      end
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url)
        spawn { raw_post(url, legacy_request(2, "tools/call", {"name" => json("hang")}), legacy_headers(sid)) rescue nil }
        sleep 50.milliseconds
        HTTP::Client.delete(url + "/mcp", headers: HTTP::Headers{"Mcp-Session-Id" => sid}).status_code.should eq 200
        select
        when cancelled.receive
        when timeout(2.seconds) then fail "in-flight request not aborted"
        end
        raw_post(url, legacy_request(3, "ping"), legacy_headers(sid)).status_code.should eq 404
      end
    end

    it "answers 503 when the session store is full" do
      server = MCP::Server.new("x", "1", sessions: MCP::Server::SessionStore.new(max_sessions: 1))
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        legacy_init(url)
        params = {"protocolVersion" => json(LEGACY), "capabilities" => json({} of String => String)}
        raw_post(url, legacy_request(1, "initialize", params), legacy_headers(version: nil)).status_code.should eq 503
      end
    end

    it "replaces an older GET stream with a newer one" do
      server = demo_server
      server.keepalive_interval = 20.milliseconds
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url)
        h = HTTP::Headers{"Accept" => "text/event-stream", "Mcp-Session-Id" => sid}
        first_done = Channel(Nil).new(1)
        received = Channel(String).new(10)
        spawn do
          HTTP::Client.get(url + "/mcp", headers: h) { |res| res.body_io.gets_to_end }
          first_done.send(nil)
        end
        sleep 50.milliseconds
        spawn do
          HTTP::Client.get(url + "/mcp", headers: h) do |res|
            MCP::Client::SSEParser.each(res.body_io) { |ev| received.send(ev.data) unless ev.data.empty? }
          end
        end
        select
        when first_done.receive
        when timeout(2.seconds) then fail "first stream was not closed"
        end
        server.notify_tools_changed
        received.receive.should contain "tools/list_changed"
        HTTP::Client.delete(url + "/mcp", headers: HTTP::Headers{"Mcp-Session-Id" => sid})
      end
    end
  end
end
