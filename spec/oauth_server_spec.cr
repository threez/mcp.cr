require "./spec_helper"

private def tokens : Hash(String, MCP::OAuth::TokenInfo)
  resource = "http://localhost/mcp"
  {
    "good"    => MCP::OAuth::TokenInfo.new("alice", ["mcp:read"], [resource]),
    "writer"  => MCP::OAuth::TokenInfo.new("bob", ["mcp:read", "mcp:write"], [resource]),
    "foreign" => MCP::OAuth::TokenInfo.new("eve", ["mcp:read"], ["https://other.example/mcp"]),
    "expired" => MCP::OAuth::TokenInfo.new("old", ["mcp:read"], [resource], expires_at: Time.utc - 1.minute),
    "noscope" => MCP::OAuth::TokenInfo.new("carol", [] of String, [resource]),
  }
end

private def protected_stack
  server = demo_server
  server.add_tool(MCP::Protocol::Tool.new("write", MCP::Schema.new.to_any)) do |_a, ctx|
    ctx.require_scopes!("mcp:write")
    "written by #{ctx.oauth.try(&.subject)}"
  end
  auth = MCP::OAuth::ResourceServer.new("http://localhost/mcp", ["https://auth.example.com"],
    verifier: ->(t : String) { tokens[t]? }, scopes_supported: ["mcp:read", "mcp:write"],
    required_scopes: ["mcp:read"], resource_name: "Demo")
  [auth, MCP::HTTPHandler.new(server, path: "/mcp", principal: MCP::OAuth.principal)] of HTTP::Handler
end

private def call(url : String, token : String?, tool = "whoami", extra = HTTP::Headers.new) : HTTP::Client::Response
  h = mcp_headers("tools/call", tool)
  h["Authorization"] = "Bearer #{token}" if token
  extra.each { |k, v| h[k] = v }
  HTTP::Client.post(url + "/mcp", headers: h, body: modern_request(1, "tools/call", {"name" => json(tool)}))
end

describe MCP::OAuth::ResourceServer do
  it "serves RFC 9728 protected resource metadata" do
    with_http_server(protected_stack) do |url|
      %w[/.well-known/oauth-protected-resource/mcp /.well-known/oauth-protected-resource].each do |path|
        res = HTTP::Client.get(url + path)
        res.status_code.should eq 200
        doc = JSON.parse(res.body)
        doc["resource"].should eq "http://localhost/mcp"
        doc["authorization_servers"].should eq json(["https://auth.example.com"])
        doc["scopes_supported"].should eq json(["mcp:read", "mcp:write"])
        doc["bearer_methods_supported"].should eq json(["header"])
        doc["resource_name"].should eq "Demo"
      end
    end
  end

  it "challenges requests without a token" do
    with_http_server(protected_stack) do |url|
      res = call(url, nil)
      res.status_code.should eq 401
      challenge = res.headers["WWW-Authenticate"]
      challenge.should start_with "Bearer "
      challenge.should contain %(resource_metadata="http://localhost/.well-known/oauth-protected-resource/mcp")
      challenge.should contain %(scope="mcp:read")
    end
  end

  it "does not let other paths reach an MCP handler without a path" do
    auth = MCP::OAuth::ResourceServer.new("http://localhost/mcp", ["https://auth.example.com"],
      verifier: ->(t : String) { tokens[t]? })
    stack = [auth, MCP::HTTPHandler.new(demo_server, principal: MCP::OAuth.principal)] of HTTP::Handler
    with_http_server(stack) do |url|
      call(url, nil).status_code.should eq 401
      call(url, "good").status_code.should eq 200
      %w[/mcp/ /other].each do |path|
        body = modern_request(1, "tools/call", {"name" => json("whoami")})
        HTTP::Client.post(url + path, headers: mcp_headers("tools/call", "whoami"), body: body).status_code.should eq 404
      end
    end
  end

  it "rejects invalid, expired and foreign-audience tokens" do
    with_http_server(protected_stack) do |url|
      %w[bogus expired foreign].each do |token|
        res = call(url, token)
        res.status_code.should eq 401
        res.headers["WWW-Authenticate"].should contain %(error="invalid_token")
      end
    end
  end

  it "demands the required scopes" do
    with_http_server(protected_stack) do |url|
      res = call(url, "noscope")
      res.status_code.should eq 403
      res.headers["WWW-Authenticate"].should contain %(error="insufficient_scope")
      res.headers["WWW-Authenticate"].should contain %(scope="mcp:read")
    end
  end

  it "passes valid tokens and the subject on" do
    with_http_server(protected_stack) do |url|
      res = call(url, "good")
      res.status_code.should eq 200
      JSON.parse(res.body)["result"]["content"][0]["text"].should eq "alice"
    end
  end

  it "ignores spoofed internal headers" do
    with_http_server(protected_stack) do |url|
      fake = MCP::OAuth::TokenInfo.new("mallory", ["mcp:read", "mcp:write"], ["http://localhost/mcp"]).to_json
      call(url, nil, extra: HTTP::Headers{MCP::OAuth::TOKEN_HEADER => fake}).status_code.should eq 401
      res = call(url, "good", "write", HTTP::Headers{MCP::OAuth::TOKEN_HEADER => fake})
      res.status_code.should eq 403
    end
  end

  it "lets tools step up with insufficient_scope" do
    with_http_server(protected_stack) do |url|
      res = call(url, "good", "write")
      res.status_code.should eq 403
      res.headers["WWW-Authenticate"].should contain %(error="insufficient_scope")
      res.headers["WWW-Authenticate"].should contain %(scope="mcp:read mcp:write")
      res.headers["WWW-Authenticate"].should contain "resource_metadata="
      ok = call(url, "writer", "write")
      JSON.parse(ok.body)["result"]["content"][0]["text"].should eq "written by bob"
    end
  end
end

describe MCP::OAuth::Introspection do
  it "verifies tokens with RFC 7662 introspection" do
    endpoint = ProcHandler.new do |ctx|
      ctx.request.headers["Authorization"].should eq "Basic #{Base64.strict_encode("rs:secret")}"
      form = URI::Params.parse(ctx.request.body.not_nil!.gets_to_end)
      body = if form["token"] == "live"
               {active: true, sub: "alice", scope: "mcp:read mcp:write", aud: "http://localhost/mcp", exp: (Time.utc + 1.hour).to_unix, client_id: "app"}
             else
               {active: false}
             end
      ctx.response.content_type = "application/json"
      ctx.response.print body.to_json
    end
    with_http_server([endpoint] of HTTP::Handler) do |url|
      verifier = MCP::OAuth::Introspection.new(url + "/introspect", "rs", "secret")
      info = verifier.call("live").not_nil!
      info.subject.should eq "alice"
      info.scopes.should eq ["mcp:read", "mcp:write"]
      info.audience.should eq ["http://localhost/mcp"]
      info.client_id.should eq "app"
      info.expired?.should be_false
      verifier.call("dead").should be_nil
    end
  end
end
