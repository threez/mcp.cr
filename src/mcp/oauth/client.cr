module MCP
  module OAuth
    # Raised when authorization fails (discovery, registration, the
    # authorization response or the token request).
    class AuthorizationError < Exception
    end

    # A parsed `WWW-Authenticate: Bearer ...` challenge.
    struct Challenge
      getter params : Hash(String, String)

      def initialize(@params : Hash(String, String))
      end

      # Parses the Bearer challenge of a `WWW-Authenticate` header (`nil` if
      # there is none). Parameters may be quoted or tokens, in any order.
      def self.parse(header : String?) : Challenge?
        return unless header
        match = header.match(/(?:\A|,)\s*Bearer(?:\s+(.*))?\z/im) || return
        rest = match[1]? || ""
        params = {} of String => String
        rest.scan(/\s*,?\s*([A-Za-z0-9_\-]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^\s,]+))/) do |m|
          key = m[1].downcase
          params[key] = m[2]? ? m[2].gsub(/\\(.)/, "\\1") : m[3]
        end
        new(params)
      end

      def resource_metadata : String?
        params["resource_metadata"]?
      end

      def scope : String?
        params["scope"]?.presence
      end

      def error : String?
        params["error"]?
      end

      def insufficient_scope? : Bool
        error == "insufficient_scope"
      end
    end

    # Client credentials, bound to the authorization server that issued them.
    record Registration, issuer : String, client_id : String, client_secret : String? = nil,
      auth_method : String? = nil

    # Tokens, bound to the authorization server that issued them.
    record Tokens, issuer : String, access_token : String, refresh_token : String? = nil,
      scope : String? = nil, expires_at : Time? = nil do
      def expired? : Bool
        (at = expires_at) ? at <= Time.utc + 10.seconds : false
      end
    end

    # Where an `Authorizer` keeps registrations and tokens. The default
    # keeps them in memory; implement it to persist them securely.
    abstract class Store
      abstract def registration(issuer : String) : Registration?
      abstract def save_registration(registration : Registration) : Nil
      abstract def tokens(issuer : String) : Tokens?
      abstract def save_tokens(tokens : Tokens) : Nil
      abstract def forget(issuer : String) : Nil
    end

    class MemoryStore < Store
      def initialize
        @registrations = {} of String => Registration
        @tokens = {} of String => Tokens
        @mutex = Mutex.new
      end

      def registration(issuer : String) : Registration?
        @mutex.synchronize { @registrations[issuer]? }
      end

      def save_registration(registration : Registration) : Nil
        @mutex.synchronize { @registrations[registration.issuer] = registration }
      end

      def tokens(issuer : String) : Tokens?
        @mutex.synchronize { @tokens[issuer]? }
      end

      def save_tokens(tokens : Tokens) : Nil
        @mutex.synchronize { @tokens[tokens.issuer] = tokens }
      end

      def forget(issuer : String) : Nil
        @mutex.synchronize do
          @registrations.delete(issuer)
          @tokens.delete(issuer)
        end
      end
    end

    # Opens the authorization URL for the user and returns the callback URL
    # the authorization server redirected to (with `code`, `state`, `iss`).
    alias UserAgent = URI -> URI

    # A user agent for automation: follows nothing, reads the redirect
    # `Location` of the authorization endpoint. Only works with
    # authorization servers that approve without user interaction.
    def self.headless_user_agent : UserAgent
      ->(url : URI) do
        client = HTTP::Client.new(url)
        begin
          response = client.get(url.request_target)
          location = response.headers["Location"]?
          unless response.status.redirection? && location
            raise AuthorizationError.new("authorization endpoint did not redirect (HTTP #{response.status_code})")
          end
          url.resolve(location)
        ensure
          client.close
        end
      end
    end

    # A user agent for interactive use: shows the authorization URL with
    # *open* (e.g. `->(url : URI) { Process.run("xdg-open", [url.to_s]) }`)
    # and waits for the redirect on a loopback HTTP server at the
    # `redirect_uri` of the `Authorizer` (which must be `http://127.0.0.1:PORT/...`
    # or `http://localhost:PORT/...`).
    def self.loopback_user_agent(redirect_uri : String, timeout : Time::Span = 5.minutes,
                                 &open : URI ->) : UserAgent
      callback = URI.parse(redirect_uri)
      ->(url : URI) do
        received = Channel(URI).new(1)
        server = HTTP::Server.new do |context|
          if context.request.path == (callback.path.presence || "/")
            context.response.content_type = "text/html"
            context.response.print "<p>Authorization complete. You can close this window.</p>"
            received.send(callback.resolve(context.request.resource)) rescue nil
          else
            context.response.status_code = 404
          end
        end
        server.bind_tcp(callback.host || "127.0.0.1", callback.port || 80)
        spawn { server.listen }
        begin
          open.call(url)
          select
          when uri = received.receive then uri
          when timeout(timeout)
            raise AuthorizationError.new("timed out waiting for the authorization redirect")
          end
        ensure
          server.close
        end
      end
    end

    # Performs MCP authorization for a client: discovery (RFC 9728, RFC 8414,
    # OpenID Connect), client registration (pre-registered, client ID
    # metadata document or RFC 7591), the authorization code flow with PKCE
    # (S256), RFC 8707 resource indicators, RFC 9207 issuer checks, scope
    # step-up and token refresh. Used by `Client::HTTPTransport`.
    #
    # ```
    # auth = MCP::OAuth::Authorizer.new(
    #   redirect_uri: "http://127.0.0.1:8976/callback",
    #   user_agent: MCP::OAuth.loopback_user_agent("http://127.0.0.1:8976/callback") { |url| puts "Open #{url}" })
    # client = MCP::Client.http("https://mcp.example.com/mcp", auth: auth)
    # ```
    class Authorizer
      property redirect_uri : String
      property client_name : String
      # A client ID metadata document URL (https, with a path); used as
      # `client_id` when the authorization server supports it.
      property client_metadata_url : String?
      property application_type : String = "native"
      getter store : Store
      property timeout : Time::Span = 30.seconds
      # Authorization attempts allowed per MCP request.
      property max_attempts : Int32 = 1

      @user_agent : UserAgent
      @issuer : String? = nil
      @requested_scope : String? = nil
      @pre_registered = {} of String => Registration
      @mutex = Mutex.new

      def initialize(*, @redirect_uri : String = "http://localhost:3000/callback", @client_name : String = "mcp.cr",
                     @client_metadata_url : String? = nil, user_agent : UserAgent? = nil,
                     @store : Store = MemoryStore.new)
        @user_agent = user_agent || OAuth.headless_user_agent
      end

      # Uses pre-registered credentials for the authorization server *issuer*.
      def pre_register(client_id : String, client_secret : String? = nil, *, issuer : String,
                       auth_method : String? = nil) : Nil
        @pre_registered[issuer] = Registration.new(issuer, client_id, client_secret, auth_method)
      end

      # The current access token, if any.
      def access_token : String?
        issuer = @issuer || return
        @store.tokens(issuer).try(&.access_token)
      end

      # Whether *challenge* asks for scopes the current token already has
      # (re-authorizing would not help).
      def futile?(challenge : Challenge) : Bool
        wanted = challenge.scope.try(&.split) || return false
        granted = granted_scopes
        !granted.empty? && (wanted - granted).empty?
      end

      private def granted_scopes : Array(String)
        issuer = @issuer || return [] of String
        tokens = @store.tokens(issuer)
        ((tokens.try(&.scope) || @requested_scope || "").split).uniq
      end

      # Obtains a token for the MCP server at *server_url* after it answered
      # with *challenge* (401 or 403). Raises `AuthorizationError`.
      def authorize(server_url : URI, challenge : Challenge?) : Nil
        @mutex.synchronize { authorize_unlocked(server_url, challenge) }
      rescue ex : IO::Error | OpenSSL::SSL::Error | URI::Error | JSON::ParseException | KeyError | TypeCastError | ArgumentError | OverflowError
        # Unreachable servers and malformed answers.
        raise AuthorizationError.new(ex.message)
      end

      private def authorize_unlocked(server_url : URI, challenge : Challenge?) : Nil
        prm = protected_resource_metadata(server_url, challenge)
        if prm
          resource = prm["resource"]?.try(&.as_s?) || raise AuthorizationError.new("protected resource metadata has no resource")
          unless resource_allowed?(server_url, resource)
            raise AuthorizationError.new("protected resource metadata names #{resource}, not this server")
          end
          issuer = prm["authorization_servers"]?.try(&.as_a?).try(&.first?).try(&.as_s?) ||
                   raise AuthorizationError.new("protected resource metadata names no authorization server")
          metadata = authorization_server_metadata(issuer) ||
                     raise AuthorizationError.new("no authorization server metadata for #{issuer}")
        else
          # 2025-03-26: the MCP server's origin is the authorization server.
          resource = nil
          issuer = origin(server_url)
          metadata = authorization_server_metadata(issuer)
        end
        check_metadata(metadata) if metadata
        bind(issuer)

        scope = select_scope(challenge, prm, metadata)
        registration = registration_for(issuer, metadata, scope)

        # Refresh when possible (refresh cannot widen the scope).
        tokens = @store.tokens(issuer)
        if tokens && (refresh = tokens.refresh_token) && !widening?(tokens, scope)
          return if refresh(issuer, metadata, registration, refresh, scope, resource, tokens)
        end

        code, verifier = authorization_code(issuer, metadata, registration, scope, resource)
        params = {"grant_type" => "authorization_code", "code" => code, "code_verifier" => verifier,
                  "redirect_uri" => redirect_uri}
        params["resource"] = resource if resource
        response = token_request(issuer, metadata, registration, params)
        save_tokens(issuer, response, scope)
      end

      # Binds to *issuer*: tokens and credentials of another authorization
      # server are never presented to this one.
      private def bind(issuer : String) : Nil
        if (previous = @issuer) && previous != issuer
          @store.forget(previous)
          @requested_scope = nil
        end
        @issuer = issuer
      end

      # ----- discovery --------------------------------------------------

      private def protected_resource_metadata(server_url : URI, challenge : Challenge?) : Hash(String, JSON::Any)?
        if url = challenge.try(&.resource_metadata)
          return fetch_json(url) || raise AuthorizationError.new("cannot fetch protected resource metadata at #{url}")
        end
        path = server_url.path.rstrip('/')
        candidates = [] of String
        candidates << "#{origin(server_url)}/.well-known/oauth-protected-resource#{path}" unless path.empty?
        candidates << "#{origin(server_url)}/.well-known/oauth-protected-resource"
        candidates.each do |candidate|
          if doc = fetch_json(candidate)
            return doc
          end
        end
        nil
      end

      private def authorization_server_metadata(issuer : String) : Hash(String, JSON::Any)?
        uri = URI.parse(issuer)
        base = origin(uri)
        path = uri.path.rstrip('/')
        candidates = if path.empty?
                       ["#{base}/.well-known/oauth-authorization-server", "#{base}/.well-known/openid-configuration"]
                     else
                       ["#{base}/.well-known/oauth-authorization-server#{path}",
                        "#{base}/.well-known/openid-configuration#{path}",
                        "#{base}#{path}/.well-known/openid-configuration"]
                     end
        candidates.each do |candidate|
          doc = fetch_json(candidate) || next
          # RFC 8414 3.3: the issuer must be exactly the one we asked for.
          unless doc["issuer"]?.try(&.as_s?) == issuer
            raise AuthorizationError.new("authorization server metadata issuer does not match #{issuer}")
          end
          return doc
        end
        nil
      end

      private def check_metadata(metadata : Hash(String, JSON::Any)) : Nil
        methods = metadata["code_challenge_methods_supported"]?.try(&.as_a?).try(&.compact_map(&.as_s?))
        unless methods && methods.includes?("S256")
          raise AuthorizationError.new("authorization server does not support PKCE with S256")
        end
        if types = metadata["response_types_supported"]?.try(&.as_a?)
          raise AuthorizationError.new("authorization server does not support the code flow") unless types.includes?(JSON::Any.new("code"))
        end
      end

      # The resource must be on the server's origin and a path prefix of it.
      private def resource_allowed?(server_url : URI, resource : String) : Bool
        configured = URI.parse(resource)
        return false unless origin(configured) == origin(server_url)
        requested = server_url.path.ends_with?('/') ? server_url.path : "#{server_url.path}/"
        allowed = configured.path.ends_with?('/') ? configured.path : "#{configured.path}/"
        requested.starts_with?(allowed)
      rescue URI::Error
        false
      end

      # ----- scope ------------------------------------------------------

      private def select_scope(challenge : Challenge?, prm : Hash(String, JSON::Any)?,
                               metadata : Hash(String, JSON::Any)?) : String?
        base = challenge.try(&.scope) ||
               prm.try(&.["scopes_supported"]?).try(&.as_a?).try(&.compact_map(&.as_s?).join(" ")).presence
        # Step-up: keep what was requested or granted before.
        scopes = (granted_scopes + (base.try(&.split) || [] of String)).uniq
        return if scopes.empty?
        offered = metadata.try(&.["scopes_supported"]?).try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        scopes << "offline_access" if offered.includes?("offline_access") && !scopes.includes?("offline_access")
        scopes.join(" ")
      end

      private def widening?(tokens : Tokens, scope : String?) : Bool
        wanted = scope.try(&.split) || return false
        granted = (tokens.scope || "").split
        !(wanted - granted).empty?
      end

      # ----- registration -----------------------------------------------

      private def registration_for(issuer : String, metadata : Hash(String, JSON::Any)?, scope : String?) : Registration
        if registration = @pre_registered[issuer]? || @store.registration(issuer)
          return registration
        end
        unless @pre_registered.empty?
          raise AuthorizationError.new("pre-registered credentials are bound to another authorization server than #{issuer}")
        end
        if (url = client_metadata_url) && metadata.try(&.["client_id_metadata_document_supported"]?).try(&.as_bool?)
          registration = Registration.new(issuer, url, nil, "none")
          @store.save_registration(registration)
          return registration
        end
        endpoint = metadata ? metadata["registration_endpoint"]?.try(&.as_s?) : "#{issuer}/register"
        raise AuthorizationError.new("authorization server #{issuer} does not support dynamic client registration") unless endpoint
        body = {
          "client_name"      => JSON::Any.new(client_name),
          "redirect_uris"    => JSON::Any.new([JSON::Any.new(redirect_uri)]),
          "grant_types"      => JSON::Any.new([JSON::Any.new("authorization_code"), JSON::Any.new("refresh_token")]),
          "response_types"   => JSON::Any.new([JSON::Any.new("code")]),
          "application_type" => JSON::Any.new(application_type),
        }
        body["scope"] = JSON::Any.new(scope) if scope
        response = post(endpoint, HTTP::Headers{"Content-Type" => "application/json", "Accept" => "application/json"}, body.to_json)
        unless response.success?
          raise AuthorizationError.new("client registration failed: HTTP #{response.status_code} #{response.body}")
        end
        data = JSON.parse(response.body)
        registration = Registration.new(issuer, data["client_id"].as_s, data["client_secret"]?.try(&.as_s?),
          data["token_endpoint_auth_method"]?.try(&.as_s?))
        @store.save_registration(registration)
        registration
      end

      # ----- authorization ----------------------------------------------

      private def authorization_code(issuer : String, metadata : Hash(String, JSON::Any)?, registration : Registration,
                                     scope : String?, resource : String?) : {String, String}
        endpoint = metadata ? (metadata["authorization_endpoint"]?.try(&.as_s?) || raise AuthorizationError.new("no authorization_endpoint")) : "#{issuer}/authorize"
        verifier = Base64.urlsafe_encode(Random::Secure.random_bytes(32), padding: false)
        challenge = Base64.urlsafe_encode(Digest::SHA256.digest(verifier), padding: false)
        state = Base64.urlsafe_encode(Random::Secure.random_bytes(16), padding: false)
        query = URI::Params.build do |p|
          p.add "response_type", "code"
          p.add "client_id", registration.client_id
          p.add "redirect_uri", redirect_uri
          p.add "code_challenge", challenge
          p.add "code_challenge_method", "S256"
          p.add "state", state
          p.add "scope", scope if scope
          p.add "resource", resource if resource
          p.add "prompt", "consent" if scope.try(&.split.includes?("offline_access"))
        end
        url = URI.parse(endpoint)
        url.query = url.query.presence ? "#{url.query}&#{query}" : query
        @requested_scope = scope

        callback = @user_agent.call(url)
        params = URI::Params.parse(callback.query || "")
        check_issuer(metadata, params["iss"]?)
        if error = params["error"]?
          raise AuthorizationError.new("authorization failed: #{error} #{params["error_description"]?}")
        end
        raise AuthorizationError.new("authorization response has a wrong state") unless params["state"]? == state
        code = params["code"]? || raise AuthorizationError.new("authorization response has no code")
        {code, verifier}
      end

      # RFC 9207: compare `iss` byte for byte with the metadata issuer.
      private def check_issuer(metadata : Hash(String, JSON::Any)?, iss : String?) : Nil
        return unless metadata
        expected = metadata["issuer"]?.try(&.as_s?)
        supported = metadata["authorization_response_iss_parameter_supported"]?.try(&.as_bool?) || false
        if iss
          raise AuthorizationError.new("authorization response iss does not match the issuer") unless iss == expected
        elsif supported
          raise AuthorizationError.new("authorization response is missing iss")
        end
      end

      # ----- tokens -----------------------------------------------------

      private def refresh(issuer : String, metadata : Hash(String, JSON::Any)?, registration : Registration,
                          refresh_token : String, scope : String?, resource : String?, old : Tokens) : Bool
        params = {"grant_type" => "refresh_token", "refresh_token" => refresh_token}
        params["scope"] = scope if scope
        params["resource"] = resource if resource
        response = token_request(issuer, metadata, registration, params)
        save_tokens(issuer, response, scope || old.scope, refresh_token)
        true
      rescue AuthorizationError
        false
      end

      private def token_request(issuer : String, metadata : Hash(String, JSON::Any)?, registration : Registration,
                                params : Hash(String, String)) : JSON::Any
        endpoint = metadata ? (metadata["token_endpoint"]?.try(&.as_s?) || raise AuthorizationError.new("no token_endpoint")) : "#{issuer}/token"
        headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"}
        form = params.dup
        case auth_method(metadata, registration)
        when "client_secret_basic"
          credentials = "#{URI.encode_www_form(registration.client_id)}:#{URI.encode_www_form(registration.client_secret || "")}"
          headers["Authorization"] = "Basic #{Base64.strict_encode(credentials)}"
        when "client_secret_post"
          form["client_id"] = registration.client_id
          form["client_secret"] = registration.client_secret || ""
        else
          form["client_id"] = registration.client_id
        end
        response = post(endpoint, headers, URI::Params.encode(form))
        data = JSON.parse(response.body) rescue nil
        unless response.success? && data && data["access_token"]?
          error = data.try(&.["error"]?).try(&.as_s?)
          @store.forget(issuer) if error.in?("invalid_client", "unauthorized_client")
          raise AuthorizationError.new("token request failed: HTTP #{response.status_code} #{error} #{data.try(&.["error_description"]?)}")
        end
        data
      end

      # Picks the token endpoint authentication method.
      private def auth_method(metadata : Hash(String, JSON::Any)?, registration : Registration) : String
        supported = metadata.try(&.["token_endpoint_auth_methods_supported"]?).try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        secret = !registration.client_secret.nil?
        if (method = registration.auth_method) && method.in?("client_secret_basic", "client_secret_post", "none") &&
           (supported.empty? || supported.includes?(method))
          return method
        end
        return secret ? "client_secret_basic" : "none" if supported.empty?
        return "client_secret_basic" if secret && supported.includes?("client_secret_basic")
        return "client_secret_post" if secret && supported.includes?("client_secret_post")
        return "none" if supported.includes?("none")
        secret ? "client_secret_post" : "none"
      end

      private def save_tokens(issuer : String, data : JSON::Any, scope : String?, old_refresh : String? = nil) : Nil
        expires = data["expires_in"]?.try { |e| e.as_i64? || e.as_f?.try(&.to_i64) }.try { |s| Time.utc + s.seconds }
        tokens = Tokens.new(issuer, data["access_token"].as_s, data["refresh_token"]?.try(&.as_s?) || old_refresh,
          data["scope"]?.try(&.as_s?) || scope, expires)
        @store.save_tokens(tokens)
      end

      # ----- HTTP -------------------------------------------------------

      private def fetch_json(url : String) : Hash(String, JSON::Any)?
        uri = URI.parse(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = timeout
        client.read_timeout = timeout
        response = client.get(uri.request_target, headers: HTTP::Headers{"Accept" => "application/json"})
        return unless response.success?
        JSON.parse(response.body).as_h?
      rescue JSON::ParseException
        nil
      ensure
        client.try &.close
      end

      private def post(url : String, headers : HTTP::Headers, body : String) : HTTP::Client::Response
        uri = URI.parse(url)
        client = HTTP::Client.new(uri)
        client.connect_timeout = timeout
        client.read_timeout = timeout
        client.post(uri.request_target, headers: headers, body: body)
      ensure
        client.try &.close
      end

      private def origin(uri : URI) : String
        port = uri.port
        default = uri.scheme == "https" ? 443 : 80
        port && port != default ? "#{uri.scheme}://#{uri.host}:#{port}" : "#{uri.scheme}://#{uri.host}"
      end
    end
  end
end
