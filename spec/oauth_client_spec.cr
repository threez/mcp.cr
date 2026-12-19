require "./spec_helper"

# A minimal OAuth 2.1 authorization server: metadata, dynamic client
# registration, auto-approving authorization endpoint and a token endpoint
# that checks PKCE and the resource indicator.
class FakeAuthServer
  include HTTP::Handler

  getter tokens = {} of String => MCP::OAuth::TokenInfo
  getter authorize_requests = [] of URI::Params
  getter token_requests = [] of URI::Params
  property issuer = ""
  property send_iss : String? = nil
  @codes = {} of String => {String, String, String?} # code => {challenge, scope, resource}

  def call(context)
    req = context.request
    case {req.method, req.path}
    when {"GET", "/.well-known/oauth-authorization-server"}
      json(context, {issuer: issuer, authorization_endpoint: "#{issuer}/authorize", token_endpoint: "#{issuer}/token",
                     registration_endpoint: "#{issuer}/register", response_types_supported: ["code"],
                     code_challenge_methods_supported: ["S256"], token_endpoint_auth_methods_supported: ["client_secret_post"],
                     authorization_response_iss_parameter_supported: true})
    when {"POST", "/register"}
      body = JSON.parse(req.body.not_nil!.gets_to_end)
      context.response.status_code = 201
      json(context, {client_id: "client-1", client_secret: "secret-1", redirect_uris: body["redirect_uris"]})
    when {"GET", "/authorize"}
      params = req.query_params
      authorize_requests << params
      code = Random::Secure.hex(8)
      @codes[code] = {params["code_challenge"], params["scope"]? || "", params["resource"]?}
      location = URI.parse(params["redirect_uri"])
      location.query = URI::Params.encode({"code" => code, "state" => params["state"], "iss" => send_iss || issuer})
      context.response.status_code = 302
      context.response.headers["Location"] = location.to_s
    when {"POST", "/token"}
      params = URI::Params.parse(req.body.not_nil!.gets_to_end)
      token_requests << params
      challenge, scope, resource = @codes.delete(params["code"]) || return error(context, "invalid_grant")
      verifier_hash = Base64.urlsafe_encode(Digest::SHA256.digest(params["code_verifier"]), padding: false)
      return error(context, "invalid_grant") unless verifier_hash == challenge && params["resource"]? == resource
      return error(context, "invalid_client") unless params["client_secret"]? == "secret-1"
      token = "at-#{Random::Secure.hex(8)}"
      tokens[token] = MCP::OAuth::TokenInfo.new("alice", scope.split, [resource || ""], "client-1")
      json(context, {access_token: token, token_type: "Bearer", expires_in: 3600, scope: scope})
    else
      context.response.status_code = 404
    end
  end

  private def json(context, data) : Nil
    context.response.content_type = "application/json"
    context.response.print data.to_json
  end

  private def error(context, code : String) : Nil
    context.response.status_code = 400
    json(context, {error: code})
  end
end

private def with_oauth_stack(&)
  as_server = FakeAuthServer.new
  with_http_server([as_server] of HTTP::Handler) do |as_url|
    as_server.issuer = as_url
    mcp = demo_server
    mcp.add_tool(MCP::Protocol::Tool.new("write", MCP::Schema.new.to_any)) do |_a, ctx|
      ctx.require_scopes!("mcp:write")
      "written"
    end
    rs_handlers = ->(base : String) do
      [MCP::OAuth::ResourceServer.new("#{base}/mcp", [as_url], verifier: ->(t : String) { as_server.tokens[t]? },
        scopes_supported: ["mcp:read", "mcp:write"], required_scopes: ["mcp:read"]),
       MCP::HTTPHandler.new(mcp, path: "/mcp", principal: MCP::OAuth.principal)] of HTTP::Handler
    end
    # The resource URI (with the port) must be known before the server starts.
    port = TCPServer.open("127.0.0.1", 0, &.local_address.port)
    base = "http://127.0.0.1:#{port}"
    server = HTTP::Server.new(rs_handlers.call(base))
    server.bind_tcp("127.0.0.1", port)
    spawn { server.listen }
    Fiber.yield
    begin
      yield base + "/mcp", as_server
    ensure
      server.close
    end
  end
end

describe MCP::OAuth::Authorizer do
  it "discovers, registers, authorizes with PKCE and calls the server" do
    with_oauth_stack do |url, as_server|
      client = MCP::Client.http(url, auth: MCP::OAuth::Authorizer.new)
      client.call_tool("whoami").text.should eq "alice"
      as_server.authorize_requests.size.should eq 1
      auth = as_server.authorize_requests.first
      auth["code_challenge_method"].should eq "S256"
      auth["resource"].should eq url
      auth["scope"].should eq "mcp:read"
      as_server.token_requests.first["client_id"].should eq "client-1"
      client.call_tool("echo", {"text" => "again"}).text.should eq "again"
      as_server.authorize_requests.size.should eq 1
      client.close
    end
  end

  it "steps up with the union of scopes on insufficient_scope" do
    with_oauth_stack do |url, as_server|
      auth = MCP::OAuth::Authorizer.new
      client = MCP::Client.http(url, auth: auth)
      # The first authorization asks for what the 401 challenge names.
      client.call_tool("whoami").text.should eq "alice"
      as_server.authorize_requests.map(&.["scope"]).should eq ["mcp:read"]
      # The tool needs mcp:write: 403 insufficient_scope, step up with the union.
      client.call_tool("write").text.should eq "written"
      as_server.authorize_requests.map(&.["scope"]).should eq ["mcp:read", "mcp:read mcp:write"]
      client.close
    end
  end

  it "rejects an authorization response with a wrong iss before the token request" do
    with_oauth_stack do |url, as_server|
      as_server.send_iss = "https://evil.example.com"
      client = MCP::Client.http(url, auth: MCP::OAuth::Authorizer.new)
      expect_raises(MCP::Client::TransportError, /iss/) { client.call_tool("whoami") }
      as_server.token_requests.should be_empty
    end
  end

  it "fails cleanly without an authorizer" do
    with_oauth_stack do |url, _as|
      expect_raises(MCP::Client::TransportError, /authorization required: HTTP 401/) do
        MCP::Client.http(url).call_tool("whoami")
      end
    end
  end

  it "completes the flow through a loopback redirect" do
    with_oauth_stack do |url, _as|
      port = TCPServer.open("127.0.0.1", 0, &.local_address.port)
      redirect = "http://127.0.0.1:#{port}/callback"
      agent = MCP::OAuth.loopback_user_agent(redirect) do |authorize_url|
        # Plays the browser: follow the authorization server's redirect.
        spawn do
          location = HTTP::Client.get(authorize_url).headers["Location"]
          HTTP::Client.get(location)
        end
      end
      client = MCP::Client.http(url, auth: MCP::OAuth::Authorizer.new(redirect_uri: redirect, user_agent: agent))
      client.call_tool("whoami").text.should eq "alice"
    end
  end
end

describe MCP::OAuth::Challenge do
  it "parses Bearer challenges in any order" do
    c = MCP::OAuth::Challenge.parse(%(Bearer error="insufficient_scope", scope="a b", resource_metadata="https://x/.well-known/oauth-protected-resource/mcp")).not_nil!
    c.insufficient_scope?.should be_true
    c.scope.should eq "a b"
    c.resource_metadata.should eq "https://x/.well-known/oauth-protected-resource/mcp"
    d = MCP::OAuth::Challenge.parse(%(bearer scope="mcp:basic",error=invalid_token, error_description="a, \\"b\\"")).not_nil!
    d.scope.should eq "mcp:basic"
    d.error.should eq "invalid_token"
    d.params["error_description"].should eq %(a, "b")
    MCP::OAuth::Challenge.parse(%(Basic realm="x")).should be_nil
    MCP::OAuth::Challenge.parse(nil).should be_nil
    MCP::OAuth::Challenge.parse("Bearer").not_nil!.params.should be_empty
  end
end
