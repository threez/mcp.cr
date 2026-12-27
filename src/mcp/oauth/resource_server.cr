module MCP
  # OAuth 2.1 support (MCP authorization).
  module OAuth
    # Internal headers through which `ResourceServer` passes the verified
    # token to the MCP handler. Values sent by clients are removed.
    TOKEN_HEADER    = "X-Mcp-Oauth-Token"
    METADATA_HEADER = "X-Mcp-Oauth-Resource-Metadata"
    # Marks requests to paths that `ResourceServer` does not protect.
    UNPROTECTED_HEADER = "X-Mcp-Oauth-Unprotected"

    # What a verifier learned about an access token.
    struct TokenInfo
      include JSON::Serializable

      # The subject (user or client) the token was issued to.
      getter subject : String?
      getter scopes : Array(String)
      # The audiences (`aud`) of the token; must include the resource.
      getter audience : Array(String)
      getter client_id : String?
      @[JSON::Field(converter: Time::EpochConverter)]
      getter expires_at : Time?

      def initialize(@subject : String? = nil, @scopes : Array(String) = [] of String,
                     @audience : Array(String) = [] of String, @client_id : String? = nil,
                     @expires_at : Time? = nil)
      end

      def expired? : Bool
        (at = expires_at) ? at <= Time.utc : false
      end

      def scope?(scope : String) : Bool
        scopes.includes?(scope)
      end
    end

    # Verifies a bearer token; returns `nil` for invalid tokens.
    alias Verifier = String -> TokenInfo?

    # Builds a `WWW-Authenticate: Bearer ...` challenge.
    def self.challenge(resource_metadata : String?, error : String? = nil, scope : String? = nil,
                       description : String? = nil) : String
      params = [] of String
      params << %(error="#{error}") if error
      if description
        params << %(error_description="#{description.gsub('"', '\'')}")
      end
      params << %(scope="#{scope}") if scope
      params << %(resource_metadata="#{resource_metadata}") if resource_metadata
      params.empty? ? "Bearer" : "Bearer #{params.join(", ")}"
    end

    # Raised (via `Context#require_scopes!`) when the token lacks scopes;
    # the HTTP transport answers `403` with an `insufficient_scope`
    # challenge so the client can step up.
    class InsufficientScope < MCP::Error
      getter required : Array(String)

      def initialize(@required : Array(String), resource_metadata : String?)
        super(ErrorCode::INVALID_REQUEST, "Insufficient scope: #{required.join(" ")}", nil, 403)
        self.www_authenticate = OAuth.challenge(resource_metadata, "insufficient_scope", required.join(" "),
          "requires #{required.join(" ")}")
      end
    end

    # An OAuth 2.1 resource server in front of `MCP::HTTPHandler` (any
    # handler, really): serves the RFC 9728 protected resource metadata,
    # demands a bearer token on the MCP endpoint, verifies it (signature,
    # expiry, audience, scopes) and passes it on.
    #
    # ```
    # auth = MCP::OAuth::ResourceServer.new(
    #   resource: "https://mcp.example.com/mcp",
    #   authorization_servers: ["https://auth.example.com"],
    #   scopes_supported: ["mcp:read", "mcp:write"],
    #   required_scopes: ["mcp:read"],
    #   verifier: MCP::OAuth::Introspection.new("https://auth.example.com/introspect", "rs", "secret").to_proc)
    #
    # HTTP::Server.new([auth, MCP::HTTPHandler.new(server, path: "/mcp",
    #   allowed_hosts: ["mcp.example.com"], principal: MCP::OAuth.principal)])
    # ```
    #
    # Tools can demand more scopes with `ctx.require_scopes!("mcp:write")`.
    class ResourceServer
      include HTTP::Handler

      getter resource : String
      getter metadata_url : String

      # * *resource*: the canonical URI of the MCP endpoint (audience of the
      #   tokens), e.g. `https://mcp.example.com/mcp`.
      # * *paths*: request paths that need a token (default: the path of
      #   *resource*).
      # * *required_scopes*: scopes every request needs.
      # * *audience_check*: reject tokens whose audience does not contain
      #   *resource* (RFC 8707); only disable for verifiers that already
      #   check it.
      def initialize(@resource : String, @authorization_servers : Array(String), *,
                     @verifier : Verifier, @scopes_supported : Array(String)? = nil,
                     @required_scopes : Array(String) = [] of String, paths : Array(String)? = nil,
                     @resource_name : String? = nil, @resource_documentation : String? = nil,
                     @audience_check : Bool = true)
        uri = URI.parse(@resource)
        @resource_path = uri.path.presence || "/"
        @paths = paths || [@resource_path]
        @metadata_path = "/.well-known/oauth-protected-resource#{@resource_path == "/" ? "" : @resource_path}"
        @metadata_url = "#{uri.scheme}://#{uri.authority}#{@metadata_path}"
      end

      def call(context : HTTP::Server::Context) : Nil
        request = context.request
        request.headers.delete(TOKEN_HEADER)
        request.headers.delete(METADATA_HEADER)
        request.headers.delete(UNPROTECTED_HEADER)
        path = request.path
        if request.method.in?("GET", "HEAD") && (path == @metadata_path || path == "/.well-known/oauth-protected-resource")
          return serve_metadata(context)
        end
        unless @paths.includes?(path)
          request.headers[UNPROTECTED_HEADER] = "1"
          return call_next(context)
        end
        # CORS preflights carry no credentials.
        return call_next(context) if request.method == "OPTIONS"

        token = bearer(request)
        unless token
          return deny(context, 401, OAuth.challenge(@metadata_url, scope: scope_hint))
        end
        info = begin
          @verifier.call(token)
        rescue ex
          Log.warn(exception: ex) { "token verification failed" }
          nil
        end
        if info.nil? || info.expired?
          return deny(context, 401, OAuth.challenge(@metadata_url, "invalid_token", description: "invalid or expired token"))
        end
        if @audience_check && !info.audience.includes?(@resource)
          return deny(context, 401, OAuth.challenge(@metadata_url, "invalid_token", description: "token is not for this resource"))
        end
        missing = @required_scopes - info.scopes
        unless missing.empty?
          return deny(context, 403, OAuth.challenge(@metadata_url, "insufficient_scope", @required_scopes.join(" ")))
        end
        request.headers[TOKEN_HEADER] = info.to_json
        request.headers[METADATA_HEADER] = @metadata_url
        call_next(context)
      end

      # The RFC 9728 metadata document.
      def metadata : Hash(String, JSON::Any)
        doc = {
          "resource"                 => JSON::Any.new(@resource),
          "authorization_servers"    => JSON::Any.new(@authorization_servers.map { |s| JSON::Any.new(s) }),
          "bearer_methods_supported" => JSON::Any.new([JSON::Any.new("header")]),
        }
        if scopes = @scopes_supported
          doc["scopes_supported"] = JSON::Any.new(scopes.map { |s| JSON::Any.new(s) })
        end
        if name = @resource_name
          doc["resource_name"] = JSON::Any.new(name)
        end
        if docs = @resource_documentation
          doc["resource_documentation"] = JSON::Any.new(docs)
        end
        doc
      end

      private def serve_metadata(context : HTTP::Server::Context) : Nil
        context.response.content_type = "application/json"
        context.response.headers["Access-Control-Allow-Origin"] = "*"
        context.response.print metadata.to_json
      end

      private def scope_hint : String?
        scopes = @required_scopes.empty? ? @scopes_supported : @required_scopes
        scopes.try { |s| s.empty? ? nil : s.join(" ") }
      end

      private def bearer(request : HTTP::Request) : String?
        header = request.headers["Authorization"]? || return
        scheme, _, value = header.partition(' ')
        return unless scheme.compare("Bearer", case_insensitive: true) == 0
        value.strip.presence
      end

      private def deny(context : HTTP::Server::Context, status : Int32, challenge : String) : Nil
        context.response.status_code = status
        context.response.headers["WWW-Authenticate"] = challenge
        context.response.headers["Access-Control-Expose-Headers"] = "WWW-Authenticate"
        context.response.content_type = "application/json"
        error = status == 401 ? "invalid_token" : "insufficient_scope"
        context.response.print({error: error}.to_json)
      end
    end

    # The token `ResourceServer` verified for *request*, if any.
    def self.token_info(request : HTTP::Request?) : TokenInfo?
      raw = request.try(&.headers[TOKEN_HEADER]?) || return
      TokenInfo.from_json(raw)
    rescue JSON::Error
      nil
    end

    # A `principal` proc for `HTTPHandler`: the token's subject (or client).
    def self.principal : HTTP::Request -> String?
      ->(request : HTTP::Request) do
        info = token_info(request)
        info.try { |i| i.subject || i.client_id }
      end
    end

    # RFC 7662 token introspection as a `Verifier`.
    class Introspection
      def initialize(@endpoint : String, @client_id : String, @client_secret : String,
                     @timeout : Time::Span = 10.seconds)
      end

      def call(token : String) : TokenInfo?
        uri = URI.parse(@endpoint)
        client = HTTP::Client.new(uri)
        client.read_timeout = @timeout
        client.connect_timeout = @timeout
        client.basic_auth(@client_id, @client_secret)
        response = client.post(uri.request_target, form: {"token" => token, "token_type_hint" => "access_token"})
        return unless response.success?
        data = JSON.parse(response.body)
        return unless data["active"]?.try(&.as_bool?)
        aud = case raw = data["aud"]?.try(&.raw)
              when String then [raw]
              when Array  then raw.compact_map(&.as_s?)
              else             [] of String
              end
        scopes = data["scope"]?.try(&.as_s?).try(&.split) || [] of String
        expires = data["exp"]?.try(&.as_i64?).try { |e| Time.unix(e) }
        TokenInfo.new(data["sub"]?.try(&.as_s?), scopes, aud, data["client_id"]?.try(&.as_s?), expires)
      ensure
        client.try &.close
      end

      def to_proc : Verifier
        ->(token : String) { call(token) }
      end
    end
  end
end
