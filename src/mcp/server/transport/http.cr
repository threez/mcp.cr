module MCP
  # Streamable HTTP transport as a plain `HTTP::Handler`, so it can be
  # mounted in a bare `HTTP::Server`, behind any middleware (authentication,
  # logging) or in a framework.
  #
  # ```
  # handler = MCP::HTTPHandler.new(server, path: "/mcp",
  #   allowed_hosts: ["mcp.example.com"],
  #   principal: ->(req : HTTP::Request) { req.headers["X-User"]? })
  #
  # # bare HTTP::Server
  # HTTP::Server.new([auth_handler, handler]).listen("127.0.0.1", 8080)
  #
  # # mux
  # mux.add_handler("/mcp", MCP::HTTPHandler.new(server))
  #
  # # Kemal
  # use MCP::HTTPHandler.new(server, path: "/mcp")
  # ```
  #
  # Modern (2026-07-28) requests are served statelessly: header/body
  # validation, JSON or SSE replies, cancellation when the client closes the
  # stream, `405` for GET/DELETE without a session. Legacy clients get
  # `initialize`, `Mcp-Session-Id` sessions (unless `sessions: false`), a GET
  # stream for server notifications, server-to-client requests on SSE and
  # cancellation through `notifications/cancelled`.
  class HTTPHandler
    include HTTP::Handler

    NAME_METHODS = {"tools/call" => "name", "resources/read" => "uri", "prompts/get" => "name"}
    # Hosts accepted by default: local addresses only, which protects local
    # servers against DNS rebinding.
    LOCAL_HOSTS = ["localhost", "127.0.0.1", "[::1]"]
    # Largest accepted JSON-RPC batch (2025-03-26 only).
    MAX_BATCH_SIZE = 100
    # Headers that must appear at most once.
    SINGLE_HEADERS = {"Host", "Origin", "MCP-Protocol-Version", "Mcp-Method", "Mcp-Name", "Mcp-Session-Id"}

    getter server : Server

    # * *path*: only handle this path and pass others on (`nil`: handle
    #   every request that reaches the handler, e.g. when a router already
    #   matched the path).
    # * *allowed_hosts*: accepted `Host` header values, with or without
    #   port (`["*"]` disables the check). Defaults to `LOCAL_HOSTS`; list
    #   your public host names when serving remotely.
    # * *allowed_origins*: accepted `Origin` values (`"*"` for any). By
    #   default an origin is accepted when its host is an allowed host.
    #   Requests without `Origin` (non-browser clients) always pass.
    # * *principal*: resolves the caller's identity from the request (after
    #   your authentication middleware ran); available as
    #   `Context#principal` and used to bind sessions and `requestState`.
    # * *sessions*: whether legacy `initialize` creates sessions.
    # * *stream_long_requests*: switch requests running longer than
    #   `Server#keepalive_interval` to SSE and send keep-alives, which also
    #   detects disconnected (modern) clients and cancels their requests.
    # * *resumable*: give SSE events of legacy sessions ids and keep them in
    #   *event_store*, so clients can resume dropped streams with
    #   `Last-Event-ID`; 2025-11-25 sessions also get a priming event with
    #   the *retry_interval* hint.
    def initialize(@server : Server, *, @path : String? = nil, @allowed_hosts : Array(String) = LOCAL_HOSTS,
                   @allowed_origins : Array(String)? = nil, @principal : (HTTP::Request -> String?)? = nil,
                   @sessions : Bool = true, @max_body_size : Int32 = 4 * 1024 * 1024,
                   @stream_long_requests : Bool = true, @resumable : Bool = true,
                   @event_store : Server::EventStore = Server::EventStore.new,
                   @retry_interval : Time::Span = 1.second)
      @inflight = {} of String => {String?, Server::CancelToken}
      @mutex = Mutex.new
    end

    def call(context : HTTP::Server::Context) : Nil
      request = context.request
      if (path = @path) && request.path != path
        return call_next(context)
      end
      # Without a path of its own, the handler must not answer on paths that a
      # `OAuth::ResourceServer` in front let through without a token.
      if @path.nil? && request.headers.has_key?(OAuth::UNPROTECTED_HEADER)
        return call_next(context)
      end
      if duplicated = SINGLE_HEADERS.find { |h| request.headers.get?(h).try(&.size.> 1) }
        return error(context, 400, MCP::Error.invalid_request("Repeated #{duplicated} header"))
      end
      unless host_allowed?(request)
        return error(context, 403, MCP::Error.new(ErrorCode::INVALID_REQUEST, "Forbidden: invalid Host"))
      end
      unless origin_allowed?(request)
        return error(context, 403, MCP::Error.new(ErrorCode::INVALID_REQUEST, "Forbidden: invalid Origin"))
      end
      case request.method
      when "POST"   then post(context)
      when "GET"    then get(context)
      when "DELETE" then delete(context)
      else
        context.response.headers["Allow"] = @sessions ? "GET, POST, DELETE" : "POST"
        context.response.status_code = 405
      end
    end

    # ---------------------------------------------------------------------
    # POST
    # ---------------------------------------------------------------------

    private def post(context : HTTP::Server::Context) : Nil
      request = context.request
      unless accepts?(request.headers["Accept"]?, "application/json", "text/event-stream")
        return error(context, 406, MCP::Error.invalid_request("Accept must list application/json and text/event-stream"))
      end
      unless request.headers["Content-Type"]?.try(&.split(';').first.strip.downcase) == "application/json"
        return error(context, 415, MCP::Error.invalid_request("Content-Type must be application/json"))
      end
      body = read_body(request)
      return error(context, 413, MCP::Error.invalid_request("Request body too large")) unless body

      message = begin
        JSONRPC.parse(body)
      rescue ex : MCP::Error
        return error(context, 400, ex, ex.request_id)
      end

      case message
      when Array(JSONRPC::Message)
        post_batch(context, message)
      when JSONRPC::Request
        post_request(context, message)
      when JSONRPC::Notification
        post_notification(context, message)
      when JSONRPC::Response
        if modern_header?(request)
          return error(context, 400, MCP::Error.invalid_request("Clients must not send responses at protocol version #{Protocol::LATEST}"))
        end
        server.handle_response(message)
        context.response.status_code = 202
      end
    end

    private def post_notification(context : HTTP::Server::Context, message : JSONRPC::Notification) : Nil
      request = context.request
      header_version = request.headers["MCP-Protocol-Version"]?
      if header_version && Protocol.modern?(header_version)
        unless server.protocol_versions.includes?(header_version)
          return error(context, 400, MCP::Error.invalid_request("Unsupported MCP-Protocol-Version: #{header_version}"))
        end
        method = request.headers["Mcp-Method"]?.try(&.strip)
        unless method == message.method
          return error(context, 400, MCP::Error.header_mismatch("Mcp-Method header does not match the notification"))
        end
      elsif header_version && !Protocol.supported?(header_version)
        return error(context, 400, MCP::Error.invalid_request("Unsupported MCP-Protocol-Version: #{header_version}"))
      end
      session = legacy_session(context) do |status, err|
        return error(context, status, err)
      end
      if id = Server.cancelled_id(message)
        # Request ids are only unique per client: without a session or a
        # principal the request could belong to anybody.
        if session || principal(request)
          @mutex.synchronize { @inflight[inflight_key(session, request, id)]? }.try &.[1].cancel
        end
      else
        peer = Server::Peer.new(Server::TransportKind::HTTP, Server::NullOutbound.new, Server::CancelToken.new,
          session, principal(request), request, header_version, @sessions)
        server.handle_notification(message, peer)
      end
      context.response.status_code = 202
    end

    private def post_request(context : HTTP::Server::Context, message : JSONRPC::Request) : Nil
      request = context.request
      header_version = request.headers["MCP-Protocol-Version"]?
      modern = message.meta.try(&.has_key?(Protocol::META_PROTOCOL_VERSION)) || false
      session = nil
      if modern
        if err = HTTPHandler.validate_headers(request.headers, message, server)
          return error(context, 400, err, message.id)
        end
      elsif message.method == "initialize"
        if id = request.headers["Mcp-Session-Id"]?
          if server.sessions[id]?
            return error(context, 400, MCP::Error.invalid_request("Session is already initialized"), message.id)
          end
          return error(context, 404, MCP::Error.invalid_request("Session not found"), message.id)
        end
      else
        session = legacy_session(context) do |status, err|
          return error(context, status, err, message.id)
        end
        if header_version && !Protocol.supported?(header_version)
          return error(context, 400, MCP::Error.new(ErrorCode::INVALID_REQUEST,
            "Unsupported MCP-Protocol-Version: #{header_version}"), message.id)
        end
      end

      outbound = if @resumable && session && (sid = session.id)
                   priming = Protocol.at_least?(session.protocol_version, "2025-11-25")
                   Server::HTTPOutbound.new(context.response, @event_store, sid, priming, @retry_interval)
                 else
                   Server::HTTPOutbound.new(context.response)
                 end
      token = Server::CancelToken.new
      key = inflight_key(session, request, message.id)
      @mutex.synchronize { @inflight[key] = {session.try(&.id), token} }
      peer = Server::Peer.new(Server::TransportKind::HTTP, outbound, token, session, principal(request),
        request, header_version, @sessions)
      stop = watchdog(outbound, token, modern)
      reply = begin
        server.handle_request(message, peer)
      ensure
        stop.close
        @mutex.synchronize { @inflight.delete(key) if @inflight[key]?.try(&.[1].same?(token)) }
      end
      if (body = reply.body) && !token.cancelled?
        if (created = reply.session) && (id = created.id)
          context.response.headers["Mcp-Session-Id"] = id
        end
        if (challenge = reply.www_authenticate) && !outbound.streaming?
          context.response.headers["WWW-Authenticate"] = challenge
        end
        outbound.finish(body, reply.status)
      else
        outbound.close
      end
    end

    # JSON-RPC batches (2025-03-26 only): answered with a JSON array.
    private def post_batch(context : HTTP::Server::Context, messages : Array(JSONRPC::Message)) : Nil
      request = context.request
      header_version = request.headers["MCP-Protocol-Version"]?
      if messages.any? { |m| m.is_a?(JSONRPC::Request) && m.meta.try(&.has_key?(Protocol::META_PROTOCOL_VERSION)) } ||
         (header_version && header_version != "2025-03-26")
        return error(context, 400, MCP::Error.invalid_request("JSON-RPC batches are only supported by protocol version 2025-03-26"))
      end
      if messages.size > MAX_BATCH_SIZE
        return error(context, 400, MCP::Error.invalid_request("Batch exceeds #{MAX_BATCH_SIZE} messages"))
      end
      if messages.any? { |m| m.is_a?(JSONRPC::Request) && m.method == "initialize" }
        return error(context, 400, MCP::Error.invalid_request("initialize must not be part of a batch"))
      end
      session = legacy_session(context) do |status, err|
        return error(context, status, err)
      end
      if session && session.protocol_version != "2025-03-26"
        return error(context, 400, MCP::Error.invalid_request("JSON-RPC batches are only supported by protocol version 2025-03-26"))
      end
      replies = [] of String
      messages.each do |m|
        case m
        when JSONRPC::Request
          outbound = Server::MemoryOutbound.new
          peer = Server::Peer.new(Server::TransportKind::HTTP, outbound, Server::CancelToken.new, session,
            principal(request), request, header_version, @sessions)
          reply = server.handle_request(m, peer)
          replies.concat(outbound.messages)
          if body = reply.body
            replies << body
          end
        when JSONRPC::Notification
          server.handle_notification(m, Server::Peer.new(Server::TransportKind::HTTP, Server::NullOutbound.new,
            Server::CancelToken.new, session, principal(request), request, header_version, @sessions))
        when JSONRPC::Response
          server.handle_response(m)
        end
      end
      if replies.empty?
        context.response.status_code = 202
      else
        context.response.content_type = "application/json"
        context.response.print "[#{replies.join(",")}]"
      end
    end

    # Validates the Streamable HTTP request metadata headers of a modern
    # request against its body. Returns the `HeaderMismatch` error, or `nil`.
    #
    # Header values are compared after trimming surrounding whitespace and
    # decoding the Base64 sentinel. A `Mcp-Param-*` header for an argument
    # that is absent or `null` is ignored; one that is missing for a present
    # argument, or that does not match it, is rejected.
    def self.validate_headers(headers : HTTP::Headers, message : JSONRPC::Request, server : Server? = nil) : MCP::Error?
      version = single(headers, "MCP-Protocol-Version")
      return MCP::Error.header_mismatch("missing MCP-Protocol-Version header") unless version
      body_version = message.meta.try(&.[Protocol::META_PROTOCOL_VERSION]?).try(&.as_s?)
      if body_version && version != body_version
        return MCP::Error.header_mismatch("MCP-Protocol-Version header value '#{version}' does not match body value '#{body_version}'")
      end

      method = single(headers, "Mcp-Method")
      return MCP::Error.header_mismatch("missing Mcp-Method header") unless method
      if method != message.method
        return MCP::Error.header_mismatch("Mcp-Method header value '#{method}' does not match body value '#{message.method}'")
      end

      if field = NAME_METHODS[message.method]?
        name = single(headers, "Mcp-Name")
        return MCP::Error.header_mismatch("missing Mcp-Name header") unless name
        decoded = HeaderValue.decode(name)
        return MCP::Error.header_mismatch("Mcp-Name header contains invalid characters") unless decoded
        body_name = message.params!["#{field}"]?.try(&.as_s?)
        if body_name && decoded != body_name
          return MCP::Error.header_mismatch("Mcp-Name header value '#{decoded}' does not match body value '#{body_name}'")
        end

        if message.method == "tools/call" && server && body_name && (tool = server.tool?(body_name))
          args = message.params!["arguments"]?
          tool.header_params.each do |param|
            header_name = "Mcp-Param-#{param.name}"
            if (all = headers.get?(header_name)) && all.size > 1
              return MCP::Error.header_mismatch("repeated #{header_name} header")
            end
            header = single(headers, header_name)
            value = dig(args, param.path)
            next if value.nil? || value.raw.nil?
            if header.nil?
              return MCP::Error.header_mismatch("missing #{header_name} header")
            elsif !HeaderValue.matches?(header, value)
              return MCP::Error.header_mismatch("#{header_name} header does not match the argument value")
            end
          end
        end
      end
      nil
    end

    # A header value with surrounding whitespace removed (RFC 9110 OWS);
    # `nil` when absent.
    private def self.single(headers : HTTP::Headers, name : String) : String?
      headers.get?(name).try(&.first?).try(&.strip(" \t"))
    end

    private def self.dig(value : JSON::Any?, path : Array(String)) : JSON::Any?
      path.each do |key|
        value = value.try(&.as_h?).try(&.[key]?)
        return unless value
      end
      value
    end

    # ---------------------------------------------------------------------
    # GET / DELETE (legacy sessions)
    # ---------------------------------------------------------------------

    private def get(context : HTTP::Server::Context) : Nil
      request = context.request
      session_id = request.headers["Mcp-Session-Id"]?
      unless @sessions && session_id
        context.response.headers["Allow"] = @sessions ? "GET, POST, DELETE" : "POST"
        return error(context, 405, MCP::Error.invalid_request("Method Not Allowed"))
      end
      session = legacy_session(context) do |status, err|
        return error(context, status, err)
      end
      return unless session
      unless accepts?(request.headers["Accept"]?, "text/event-stream")
        return error(context, 406, MCP::Error.invalid_request("Accept must list text/event-stream"))
      end
      if @resumable && (last = request.headers["Last-Event-ID"]?) && (found = @event_store.resolve(last, session_id))
        return replay(context, *found)
      end

      outbound = Server::HTTPOutbound.new(context.response)
      outbound.start_stream
      # A newer GET stream replaces the previous one, so every message goes
      # to exactly one stream.
      if (old = session.stream).is_a?(Server::HTTPOutbound)
        old.close
      end
      session.stream = outbound
      begin
        loop do
          sleep server.keepalive_interval
          break if outbound.closed? || server.sessions[session_id]?.nil?
          outbound.keepalive
        end
      rescue Server::Closed
      ensure
        session.stream = nil if session.stream.same?(outbound)
        outbound.close
      end
    end

    private def delete(context : HTTP::Server::Context) : Nil
      session_id = context.request.headers["Mcp-Session-Id"]?
      unless @sessions && session_id
        context.response.headers["Allow"] = @sessions ? "GET, POST, DELETE" : "POST"
        return error(context, 405, MCP::Error.invalid_request("Method Not Allowed"))
      end
      session = legacy_session(context) do |status, err|
        return error(context, status, err)
      end
      return unless session
      server.sessions.delete(session_id)
      @event_store.drop_session(session_id)
      if (stream = session.stream).is_a?(Server::HTTPOutbound)
        stream.close
      end
      # Abort the session's running requests.
      @mutex.synchronize { @inflight.values.select { |(sid, _)| sid == session_id } }.each(&.[1].cancel)
      context.response.status_code = 200
    end

    # Replays a stored response stream after sequence *after* and follows it
    # until it finishes.
    private def replay(context : HTTP::Server::Context, stream : Server::EventStore::Stream, after : Int64) : Nil
      outbound = Server::HTTPOutbound.new(context.response)
      outbound.start_stream
      loop do
        events, waiter = @event_store.poll(stream, after)
        events.each do |(id, message)|
          outbound.replay(message, id)
          after = id.rpartition('_')[2].to_i64
        end
        break unless waiter
        select
        when waiter.receive?
        when timeout(server.keepalive_interval)
          outbound.keepalive
        end
      end
    rescue Server::Closed
    ensure
      outbound.try &.close
    end

    # ---------------------------------------------------------------------
    # Helpers
    # ---------------------------------------------------------------------

    # The session named by `Mcp-Session-Id` (nil if none was sent). Yields
    # the HTTP status and error to answer with if it is unknown or belongs to
    # another principal.
    private def legacy_session(context : HTTP::Server::Context, & : Int32, MCP::Error ->) : Server::Session?
      id = context.request.headers["Mcp-Session-Id"]?
      return unless id && @sessions
      session = server.sessions[id]?
      if session.nil? || session.principal != principal(context.request)
        yield 404, MCP::Error.invalid_request("Session not found")
        return
      end
      session
    end

    # Identifies an in-flight request for `notifications/cancelled`: the
    # session (or, without one, the principal) plus the request id.
    private def inflight_key(session : Server::Session?, request : HTTP::Request, id : RequestId) : String
      "#{session.try(&.id) || "-"}\u0000#{principal(request) || ""}\u0000#{id}"
    end

    private def principal(request : HTTP::Request) : String?
      @principal.try &.call(request)
    end

    private def modern_header?(request : HTTP::Request) : Bool
      request.headers["MCP-Protocol-Version"]?.try { |v| Protocol.modern?(v) } || false
    end

    private def watchdog(outbound : Server::HTTPOutbound, token : Server::CancelToken, modern : Bool) : Channel(Nil)
      stop = Channel(Nil).new
      return stop unless @stream_long_requests
      spawn do
        loop do
          select
          when stop.receive?
            break
          when timeout(server.keepalive_interval)
            begin
              outbound.start_stream
              outbound.keepalive
            rescue Server::Closed
              # Closing the stream cancels only in the modern era.
              token.cancel if modern
              break
            end
          end
        end
      end
      stop
    end

    private def read_body(request : HTTP::Request) : String?
      if (length = request.headers["Content-Length"]?.try(&.to_i64?)) && length > @max_body_size
        return
      end
      io = request.body || return ""
      buffer = IO::Memory.new
      IO.copy(io, buffer, @max_body_size + 1)
      buffer.size > @max_body_size ? nil : buffer.to_s
    end

    private def accepts?(header : String?, *types : String) : Bool
      return true if header.nil? || header.strip.empty?
      media = header.split(',').map(&.split(';').first.strip.downcase)
      return true if media.includes?("*/*")
      types.all? { |t| media.includes?(t) || media.includes?("#{t.split('/').first}/*") }
    end

    private def host_allowed?(request : HTTP::Request) : Bool
      return true if @allowed_hosts.includes?("*")
      host = request.headers["Host"]? || return false
      allowed_host?(host)
    end

    # Whether *authority* (`host` or `host:port`) is allowed.
    private def allowed_host?(authority : String) : Bool
      authority = authority.downcase
      name = authority.starts_with?('[') ? authority.split(']').first + "]" : authority.split(':').first
      @allowed_hosts.any? do |allowed|
        allowed = allowed.downcase
        allowed == authority || allowed == name
      end
    end

    private def origin_allowed?(request : HTTP::Request) : Bool
      origin = request.headers["Origin"]?
      return true unless origin
      if list = @allowed_origins
        return list.includes?("*") || list.includes?(origin)
      end
      uri = URI.parse(origin)
      return false unless {"http", "https"}.includes?(uri.scheme)
      host = uri.host.presence || return false
      authority = uri.port ? "#{host}:#{uri.port}" : host
      if @allowed_hosts.includes?("*")
        # No host allow-list: the origin must at least match the Host header.
        request_host = request.headers["Host"]? || return false
        return true if authority.compare(request_host, case_insensitive: true) == 0
        default_port = uri.scheme == "https" ? 443 : 80
        return uri.port.nil? && request_host.compare("#{host}:#{default_port}", case_insensitive: true) == 0
      end
      allowed_host?(authority)
    rescue URI::Error
      false
    end

    private def error(context : HTTP::Server::Context, status : Int32, err : MCP::Error, id : RequestId? = nil) : Nil
      context.response.status_code = status
      context.response.content_type = "application/json"
      context.response.print JSONRPC.error(id, err)
    end
  end
end
