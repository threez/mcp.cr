require "./spec_helper"

private def post(url : String, body : String, headers : HTTP::Headers) : HTTP::Client::Response
  HTTP::Client.post(url + "/mcp", headers: headers, body: body)
end

private def modern_post(url, id, method, params = {} of String => JSON::Any, name : String? = nil, headers = HTTP::Headers.new, caps = {} of String => JSON::Any)
  h = mcp_headers(method, name)
  headers.each { |k, v| h[k] = v }
  post(url, modern_request(id, method, params, caps), h)
end

private def legacy_headers(session : String? = nil, version : String? = LEGACY) : HTTP::Headers
  h = HTTP::Headers{"Content-Type" => "application/json", "Accept" => "application/json, text/event-stream"}
  h["MCP-Protocol-Version"] = version if version
  h["Mcp-Session-Id"] = session if session
  h
end

private def legacy_init(url, caps = {} of String => JSON::Any, headers = HTTP::Headers.new) : String?
  params = {"protocolVersion" => json(LEGACY), "capabilities" => JSON::Any.new(caps), "clientInfo" => json({"name" => "l", "version" => "1"})}
  h = legacy_headers(version: nil)
  headers.each { |k, v| h[k] = v }
  res = post(url, legacy_request(1, "initialize", params), h)
  res.status_code.should eq 200
  JSON.parse(res.body)["result"]["protocolVersion"].should eq LEGACY
  id = res.headers["Mcp-Session-Id"]?
  h2 = legacy_headers(id)
  headers.each { |k, v| h2[k] = v }
  post(url, MCP::JSONRPC.notification("notifications/initialized"), h2).status_code.should eq 202
  id
end

private def handler(**opts)
  MCP::HTTPHandler.new(demo_server, **opts)
end

describe MCP::HTTPHandler do
  describe "modern requests" do
    it "answers with JSON" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        res = modern_post(url, 1, "tools/call", {"name" => json("echo"), "arguments" => json({"text" => "hi"})}, "echo")
        res.status_code.should eq 200
        res.content_type.should eq "application/json"
        res.headers["Mcp-Session-Id"]?.should be_nil
        JSON.parse(res.body)["result"]["content"][0]["text"].should eq "hi"
      end
    end

    it "streams progress as SSE followed by the response" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        params = {"name" => json("slow"), "arguments" => json({"steps" => 2}),
                  "_meta" => modern_meta(extra: {"progressToken" => json(1)})}
        h = mcp_headers("tools/call", "slow")
        res = post(url, MCP::JSONRPC.request(5_i64, "tools/call", params), h)
        res.status_code.should eq 200
        res.content_type.should eq "text/event-stream"
        res.headers["X-Accel-Buffering"].should eq "no"
        msgs = sse_messages(res.body)
        msgs.map { |m| m["method"]?.try(&.as_s) || "response" }.should eq ["notifications/progress", "notifications/progress", "response"]
        msgs.last["result"]["content"][0]["text"].should eq "done"
      end
    end

    it "accepts notifications with 202 and no body" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        res = post(url, MCP::JSONRPC.notification("notifications/cancelled", {"requestId" => json(1)}), mcp_headers("notifications/cancelled"))
        res.status_code.should eq 202
        res.body.should be_empty
      end
    end

    it "maps protocol errors to HTTP statuses" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        res = post(url, modern_request(1, "tools/list", version: "1900-01-01"), mcp_headers("tools/list", version: "1900-01-01"))
        res.status_code.should eq 400
        JSON.parse(res.body)["error"]["code"].should eq -32022

        res = post(url, legacy_request(2, "tools/list"), mcp_headers("tools/list"))
        res.status_code.should eq 400
        JSON.parse(res.body)["error"]["code"].should eq -32602

        res = modern_post(url, 3, "no/such")
        res.status_code.should eq 404
        JSON.parse(res.body)["error"]["code"].should eq -32601

        res = modern_post(url, 4, "tools/call", {"name" => json("confirm")}, "confirm")
        res.status_code.should eq 400
        JSON.parse(res.body)["error"]["code"].should eq -32021

        res = modern_post(url, 5, "tools/call", {"name" => json("nope")}, "nope")
        res.status_code.should eq 200
        JSON.parse(res.body)["error"]["code"].should eq -32602
      end
    end

    describe "header validation" do
      body = ->(args : Hash(String, JSON::Any)) { modern_request(1, "tools/call", {"name" => json("region"), "arguments" => JSON::Any.new(args)}) }

      [
        {"missing MCP-Protocol-Version", ->(h : HTTP::Headers) { h.delete("MCP-Protocol-Version") }},
        {"version mismatch", ->(h : HTTP::Headers) { h["MCP-Protocol-Version"] = LEGACY }},
        {"missing Mcp-Method", ->(h : HTTP::Headers) { h.delete("Mcp-Method") }},
        {"method mismatch", ->(h : HTTP::Headers) { h["Mcp-Method"] = "tools/list" }},
        {"method case differs", ->(h : HTTP::Headers) { h["Mcp-Method"] = "Tools/Call" }},
        {"missing Mcp-Name", ->(h : HTTP::Headers) { h.delete("Mcp-Name") }},
        {"name mismatch", ->(h : HTTP::Headers) { h["Mcp-Name"] = "echo" }},
        {"bad base64 name", ->(h : HTTP::Headers) { h["Mcp-Name"] = "=?base64?***?=" }},
        {"missing Mcp-Param", ->(h : HTTP::Headers) { h.delete("Mcp-Param-Region") }},
        {"param mismatch", ->(h : HTTP::Headers) { h["Mcp-Param-Region"] = "eu" }},
        {"repeated Mcp-Param", ->(h : HTTP::Headers) { h.add("Mcp-Param-Region", "us-west1") }},
      ].each do |(label, mutate)|
        it "rejects #{label} with 400 / -32020" do
          with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
            h = mcp_headers("tools/call", "region")
            h["Mcp-Param-Region"] = "us-west1"
            mutate.call(h)
            res = post(url, body.call({"region" => json("us-west1")}), h)
            res.status_code.should eq 400
            JSON.parse(res.body)["error"]["code"].should eq -32020
          end
        end
      end

      it "accepts matching, base64-encoded and numerically equal headers" do
        with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
          h = mcp_headers("tools/call", MCP::HeaderValue.encode("region"))
          h["Mcp-Param-Region"] = MCP::HeaderValue.encode("Zürich")
          h["mcp-param-shard"] = "42.0"
          res = post(url, body.call({"region" => json("Zürich"), "shard" => json(42), "query" => json(nil)}), h)
          res.status_code.should eq 200
          JSON.parse(res.body)["result"]["content"][0]["text"].should eq "Zürich"
        end
      end

      it "validates Mcp-Name for resources/read and prompts/get" do
        with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
          modern_post(url, 1, "resources/read", {"uri" => json("demo://status")}, "demo://status").status_code.should eq 200
          modern_post(url, 2, "resources/read", {"uri" => json("demo://status")}, "demo://other").status_code.should eq 400
          modern_post(url, 3, "prompts/get", {"name" => json("greet"), "arguments" => json({"name" => "x"})}).status_code.should eq 400
        end
      end
    end

    it "ignores Mcp-Session-Id on modern requests" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        modern_post(url, 1, "tools/list", headers: HTTP::Headers{"Mcp-Session-Id" => "bogus"}).status_code.should eq 200
      end
    end

    it "answers MRTR over HTTP" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        caps = {"elicitation" => json({} of String => String)}
        res = JSON.parse(modern_post(url, 1, "tools/call", {"name" => json("confirm")}, "confirm", caps: caps).body)["result"]
        res["resultType"].should eq "input_required"
        retry = {"name" => json("confirm"), "requestState" => res["requestState"],
                 "inputResponses" => json({"confirm" => {"action" => "accept", "content" => {"ok" => true}}})}
        JSON.parse(modern_post(url, 2, "tools/call", retry, "confirm", caps: caps).body)["result"]["content"][0]["text"].should eq "confirmed"
      end
    end
  end

  describe "transport rules" do
    it "validates Origin" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        port = URI.parse(url).port
        res = modern_post(url, 1, "tools/list", headers: HTTP::Headers{"Origin" => "http://evil.example"})
        res.status_code.should eq 403
        JSON.parse(res.body).as_h.has_key?("id").should be_false
        modern_post(url, 1, "tools/list", headers: HTTP::Headers{"Origin" => "http://127.0.0.1:#{port}"}).status_code.should eq 200
      end
      with_http_server([handler(path: "/mcp", allowed_origins: ["https://app.example"])] of HTTP::Handler) do |url|
        modern_post(url, 1, "tools/list", headers: HTTP::Headers{"Origin" => "https://app.example"}).status_code.should eq 200
        modern_post(url, 1, "tools/list", headers: HTTP::Headers{"Origin" => "https://other.example"}).status_code.should eq 403
      end
    end

    it "rejects bad Accept, Content-Type, bodies and methods" do
      with_http_server([handler(path: "/mcp", max_body_size: 1000)] of HTTP::Handler) do |url|
        h = mcp_headers("tools/list")
        h["Accept"] = "application/json"
        post(url, modern_request(1, "tools/list"), h).status_code.should eq 406
        h = mcp_headers("tools/list")
        h["Content-Type"] = "text/plain"
        post(url, modern_request(1, "tools/list"), h).status_code.should eq 415
        res = post(url, "{oops", mcp_headers("tools/list"))
        res.status_code.should eq 400
        JSON.parse(res.body)["error"]["code"].should eq -32700
        post(url, "x" * 2000, mcp_headers("tools/list")).status_code.should eq 413
        HTTP::Client.get(url + "/mcp").status_code.should eq 405
        HTTP::Client.delete(url + "/mcp").status_code.should eq 405
        HTTP::Client.put(url + "/mcp").status_code.should eq 405
        HTTP::Client.get(url + "/other").status_code.should eq 404
      end
    end

    it "rejects modern batches" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        post(url, "[#{modern_request(1, "tools/list")}]", mcp_headers("tools/list")).status_code.should eq 400
      end
    end

    it "switches long requests to SSE with keep-alives" do
      server = demo_server
      server.keepalive_interval = 50.milliseconds
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        res = modern_post(url, 1, "tools/call", {"name" => json("sleepy"), "arguments" => json({"ms" => 200})}, "sleepy")
        res.content_type.should eq "text/event-stream"
        res.body.should contain ":\r\n"
        sse_messages(res.body).last["result"]["content"][0]["text"].should eq "awake"
      end
    end

    it "cancels the request when the client disconnects" do
      server = demo_server
      server.keepalive_interval = 20.milliseconds
      cancelled = Channel(Bool).new(1)
      server.add_tool(MCP::Protocol::Tool.new("hang", MCP::Schema.new.to_any)) do |_a, ctx|
        200.times do
          if ctx.cancelled?
            cancelled.send(true)
            break
          end
          sleep 10.milliseconds
        end
        "never"
      end
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        client = HTTP::Client.new(URI.parse(url))
        spawn do
          client.post("/mcp", headers: mcp_headers("tools/call", "hang"), body: modern_request(1, "tools/call", {"name" => json("hang")})) do |res|
            res.body_io.gets_to_end
          end
        rescue IO::Error
        end
        sleep 100.milliseconds
        client.close
        select
        when v = cancelled.receive then v.should be_true
        when timeout(2.seconds) then fail "request was not cancelled"
        end
      end
    end
  end

  describe "legacy sessions" do
    it "creates, uses and deletes sessions" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url).not_nil!
        res = post(url, legacy_request(2, "tools/list"), legacy_headers(sid))
        res.status_code.should eq 200
        JSON.parse(res.body)["result"].as_h.has_key?("resultType").should be_false

        post(url, legacy_request(3, "tools/list"), legacy_headers("unknown")).status_code.should eq 404
        res = post(url, legacy_request(4, "tools/list"), legacy_headers(nil))
        res.status_code.should eq 400
        post(url, legacy_request(5, "tools/list"), legacy_headers(sid, "1999-01-01")).status_code.should eq 400
        res = post(url, legacy_request(6, "no/such"), legacy_headers(sid))
        res.status_code.should eq 200
        JSON.parse(res.body)["error"]["code"].should eq -32601

        HTTP::Client.delete(url + "/mcp", headers: HTTP::Headers{"Mcp-Session-Id" => sid}).status_code.should eq 200
        post(url, legacy_request(7, "tools/list"), legacy_headers(sid)).status_code.should eq 404
        HTTP::Client.delete(url + "/mcp", headers: HTTP::Headers{"Mcp-Session-Id" => sid}).status_code.should eq 404
      end
    end

    it "binds sessions to the principal" do
      principal = ->(r : HTTP::Request) { r.headers["X-User"]? }
      with_http_server([handler(path: "/mcp", principal: principal)] of HTTP::Handler) do |url|
        sid = legacy_init(url, headers: HTTP::Headers{"X-User" => "alice"}).not_nil!
        h = legacy_headers(sid)
        h["X-User"] = "alice"
        res = post(url, legacy_request(2, "tools/call", {"name" => json("whoami")}), h)
        JSON.parse(res.body)["result"]["content"][0]["text"].should eq "alice"
        h["X-User"] = "bob"
        post(url, legacy_request(3, "tools/list"), h).status_code.should eq 404
      end
    end

    it "serves stateless legacy clients when sessions are disabled" do
      with_http_server([handler(path: "/mcp", sessions: false)] of HTTP::Handler) do |url|
        legacy_init(url).should be_nil
        res = post(url, legacy_request(2, "tools/call", {"name" => json("echo"), "arguments" => json({"text" => "x"})}), legacy_headers)
        JSON.parse(res.body)["result"]["content"][0]["text"].should eq "x"
        # no header: assumed 2025-03-26
        res = post(url, legacy_request(3, "tools/list"), legacy_headers(version: nil))
        res.status_code.should eq 200
        HTTP::Client.delete(url + "/mcp").status_code.should eq 405
        res = post(url, "[#{legacy_request(4, "ping")},#{legacy_request(5, "ping")}]", legacy_headers(version: "2025-03-26"))
        JSON.parse(res.body).as_a.size.should eq 2
      end
    end

    it "sends server-to-client requests on the response stream" do
      with_http_server([handler(path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url, {"elicitation" => json({} of String => String)}).not_nil!
        client = HTTP::Client.new(URI.parse(url))
        client.post("/mcp", headers: legacy_headers(sid), body: legacy_request(2, "tools/call", {"name" => json("confirm")})) do |res|
          res.content_type.should eq "text/event-stream"
          MCP::Client::SSEParser.each(res.body_io) do |ev|
            next if ev.data.empty?
            msg = JSON.parse(ev.data)
            if msg["method"]? == "elicitation/create"
              answer = {jsonrpc: "2.0", id: msg["id"], result: {action: "accept", content: {ok: true}}}.to_json
              post(url, answer, legacy_headers(sid)).status_code.should eq 202
            else
              msg["id"].should eq 2
              msg["result"]["content"][0]["text"].should eq "confirmed"
              break
            end
          end
        end
      end
    end

    it "delivers notifications on the GET stream" do
      server = demo_server
      server.keepalive_interval = 50.milliseconds
      with_http_server([MCP::HTTPHandler.new(server, path: "/mcp")] of HTTP::Handler) do |url|
        sid = legacy_init(url).not_nil!
        received = Channel(JSON::Any).new(10)
        spawn do
          h = HTTP::Headers{"Accept" => "text/event-stream", "Mcp-Session-Id" => sid}
          HTTP::Client.get(url + "/mcp", headers: h) do |res|
            res.content_type.should eq "text/event-stream"
            MCP::Client::SSEParser.each(res.body_io) { |ev| received.send(JSON.parse(ev.data)) }
          end
        end
        sleep 100.milliseconds
        server.notify_tools_changed
        select
        when msg = received.receive then msg["method"].should eq "notifications/tools/list_changed"
        when timeout(2.seconds) then fail "no notification on GET stream"
        end
        HTTP::Client.delete(url + "/mcp", headers: HTTP::Headers{"Mcp-Session-Id" => sid})
      end
    end
  end
end
