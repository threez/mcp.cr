module MCP
  class Client
    # Streamable HTTP: every message is a POST to the MCP endpoint; replies
    # are JSON or SSE.
    #
    # Legacy (2025-era) support: sessions (`Mcp-Session-Id`), the GET
    # notification stream (reconnected when it drops), resumption of
    # response streams with `Last-Event-ID`, and `notifications/cancelled`
    # when a request is abandoned. In the modern era abandoning a request
    # just closes its stream.
    class HTTPTransport < Transport
      # Headers the transport owns; configured headers cannot override them.
      RESERVED_HEADERS = {"mcp-protocol-version", "mcp-method", "mcp-name", "mcp-session-id",
                          "content-type", "accept", "last-event-id"}
      # How often a dropped response stream is resumed before giving up.
      MAX_RESUME_ATTEMPTS = 5

      getter uri : URI
      getter session_id : String?
      # OAuth authorization for servers that demand it (401/403 challenges).
      property auth : OAuth::Authorizer?
      @legacy_version : String? = nil
      @stream_cancel : Channel(Nil)? = nil

      # *headers* are sent with every request (for example `Authorization`).
      def initialize(url : String | URI, headers : HTTP::Headers = HTTP::Headers.new,
                     @tls : HTTP::Client::TLSContext = nil, @auth : OAuth::Authorizer? = nil)
        @uri = url.is_a?(URI) ? url : URI.parse(url)
        @headers = HTTP::Headers.new
        headers.each do |name, values|
          lower = name.downcase
          next if RESERVED_HEADERS.includes?(lower) || lower.starts_with?("mcp-param-")
          values.each { |v| @headers.add(name, v) }
        end
      end

      def http? : Bool
        true
      end

      def legacy_initialized(version : String) : Nil
        @legacy_version = version
        ready = open_stream
        # Servers send requests unrelated to a client request on the GET
        # stream; wait until it is established so none are lost.
        select
        when ready.receive?
        when timeout(2.seconds)
        end
      end

      # Forgets the legacy session (after it expired).
      def reset_session : Nil
        @stream_cancel.try &.close
        @stream_cancel = nil
        @session_id = nil
        @legacy_version = nil
      end

      def request(request : JSONRPC::Request, headers : HTTP::Headers, timeout : Time::Span,
                  cancel : Channel(Nil)? = nil,
                  on_notification : (JSONRPC::Notification ->)? = nil) : JSONRPC::Response
        with_auth { request_once(request, headers, timeout, cancel, on_notification) }
      end

      # Runs *block*; when the server answers with an OAuth challenge and an
      # `Authorizer` is configured, authorizes (or steps up) and runs it
      # again, at most `Authorizer#max_attempts` times.
      private def with_auth(&)
        attempts = 0
        loop do
          return yield
        rescue ex : AuthChallenge
          auth = @auth
          if auth.nil? || attempts >= auth.max_attempts ||
             (ex.status == 403 && (!ex.challenge.insufficient_scope? || auth.futile?(ex.challenge)))
            raise TransportError.new("authorization required: HTTP #{ex.status}", ex.status)
          end
          attempts += 1
          begin
            auth.authorize(@uri, ex.challenge)
          rescue err : OAuth::AuthorizationError
            raise TransportError.new("authorization failed: #{err.message}", ex.status)
          end
        end
      end

      private def request_once(request : JSONRPC::Request, headers : HTTP::Headers, timeout : Time::Span,
                               cancel : Channel(Nil)?,
                               on_notification : (JSONRPC::Notification ->)?) : JSONRPC::Response
        h = build_headers(headers)
        h["Accept"] = "application/json, text/event-stream"
        h["Content-Type"] = "application/json"
        legacy = !@legacy_version.nil?
        stream = StreamState.new
        client = new_client(timeout)
        outcome = nil
        done = Channel(Nil).new
        # Enforces the total timeout (keep-alives and progress do not extend
        # it) and cancellation by closing the connection.
        ::spawn do
          abort = cancel || Channel(Nil).new
          select
          when done.receive?
          when abort.receive?
            outcome = :cancelled
            client.close rescue nil
          when timeout(timeout)
            outcome = :timeout
            client.close rescue nil
          end
        end
        begin
          response = client.post(path, headers: h, body: request.to_json) do |res|
            read_response(res, request, on_notification, stream)
          end
          attempts = 0
          while response.nil?
            # The stream ended before the response: resume it (2025-11-25
            # servers close streams after a priming event to make clients
            # poll).
            if stream.last_event_id.nil? || attempts >= MAX_RESUME_ATTEMPTS || !outcome.nil?
              raise TransportError.new("event stream ended without a response")
            end
            attempts += 1
            sleep stream.retry
            raise TransportError.new("event stream ended without a response") unless outcome.nil?
            client.close rescue nil
            client = new_client(timeout)
            response = resume(client, request, on_notification, stream)
          end
          response
        rescue ex : IO::Error | Socket::Error | OpenSSL::SSL::Error | SSEParser::TooLarge
          case outcome
          when :timeout   then raise TimeoutError.new("#{request.method} timed out after #{timeout}")
          when :cancelled then raise Cancelled.new
          end
          raise TransportError.new("HTTP request failed: #{ex.message}")
        ensure
          done.close
          client.close rescue nil
          # Legacy servers need an explicit cancellation; `initialize` is
          # never cancelled.
          if outcome && legacy && request.method != "initialize"
            reason = outcome == :timeout ? "timeout" : "cancelled by client"
            ::spawn { cancel_remote(request.id, reason) }
          end
        end
      end

      def notify(notification : JSONRPC::Notification, headers : HTTP::Headers) : Nil
        with_auth { post_message(notification.to_json, headers) }
      end

      # Raised for 401/403 answers carrying a Bearer challenge.
      class AuthChallenge < TransportError
        getter challenge : OAuth::Challenge

        def initialize(@challenge : OAuth::Challenge, status : Int32)
          super("authorization required", status)
        end
      end

      private def check_challenge(status : Int32, headers : HTTP::Headers) : Nil
        return unless status == 401 || status == 403
        challenge = OAuth::Challenge.parse(headers["WWW-Authenticate"]?) || return
        raise AuthChallenge.new(challenge, status)
      end

      # Ends the legacy session (DELETE) and the GET stream.
      def close : Nil
        @stream_cancel.try &.close
        if @session_id
          client = new_client(5.seconds)
          begin
            client.delete(path, headers: build_headers(HTTP::Headers.new))
          rescue IO::Error | Socket::Error | OpenSSL::SSL::Error
          ensure
            client.close rescue nil
          end
          @session_id = nil
        end
      end

      # Progress of one response stream, for resumption.
      private class StreamState
        property last_event_id : String? = nil
        property retry : Time::Span = 1.second
      end

      # Reads a POST response: the JSON-RPC response, or `nil` when an SSE
      # stream ended before it.
      private def read_response(response : HTTP::Client::Response, request : JSONRPC::Request,
                                on_notification : (JSONRPC::Notification ->)?, stream : StreamState) : JSONRPC::Response?
        if id = response.headers["Mcp-Session-Id"]?
          @session_id = id
        end
        check_challenge(response.status_code, response.headers)
        if response.status_code == 404 && @session_id && request.method != "initialize"
          @session_id = nil
          raise SessionExpired.new("session expired", 404)
        end
        if response.success? && response.mime_type.try(&.media_type) == "text/event-stream"
          return read_stream(response.body_io, request, on_notification, stream)
        end
        body = response.body_io.try(&.gets_to_end) || ""
        if (message = parse(body)) && message.is_a?(JSONRPC::Response)
          return message
        end
        raise TransportError.new("unexpected HTTP #{response.status_code} response", response.status_code, body)
      end

      # Resumes a response stream with GET and `Last-Event-ID`.
      private def resume(client : HTTP::Client, request : JSONRPC::Request,
                         on_notification : (JSONRPC::Notification ->)?, stream : StreamState) : JSONRPC::Response?
        h = build_headers(HTTP::Headers.new)
        h["Accept"] = "text/event-stream"
        if id = stream.last_event_id
          h["Last-Event-ID"] = id
        end
        client.get(path, headers: h) do |res|
          unless res.success? && res.mime_type.try(&.media_type) == "text/event-stream"
            raise TransportError.new("cannot resume event stream: HTTP #{res.status_code}", res.status_code)
          end
          read_stream(res.body_io, request, on_notification, stream)
        end
      end

      private def read_stream(io : IO, request : JSONRPC::Request, on_notification : (JSONRPC::Notification ->)?,
                              stream : StreamState) : JSONRPC::Response?
        SSEParser.each(io, max_message_size) do |event|
          if id = event.id
            stream.last_event_id = id
          end
          if ms = event.retry
            stream.retry = ms.milliseconds
          end
          next if event.data.empty?
          message = parse(event.data) || next
          case message
          when JSONRPC::Response
            return message if message.id.to_s == request.id.to_s
          when JSONRPC::Notification
            if handler = on_notification
              handler.call(message)
            else
              dispatch_notification(message)
            end
          when JSONRPC::Request
            handle_server_request(message)
          end
        end
        nil
      end

      private def handle_server_request(message : JSONRPC::Request) : Nil
        if modern?
          Log.warn { "dropping server request #{message.method}: not allowed in the modern era" }
          return
        end
        ::spawn do
          post_message(answer(message).to_json, HTTP::Headers.new)
        rescue ClientError
        end
      end

      private def cancel_remote(id : RequestId, reason : String) : Nil
        params = {"requestId" => JSON::Any.new(id), "reason" => JSON::Any.new(reason)}
        post_message(JSONRPC.notification("notifications/cancelled", params), HTTP::Headers.new)
      rescue ClientError
      end

      private def parse(data : String) : JSONRPC::Message?
        message = JSONRPC.parse(data)
        message.is_a?(Array) ? nil : message
      rescue MCP::Error
        nil
      end

      private def post_message(body : String, headers : HTTP::Headers) : Nil
        h = build_headers(headers)
        h["Accept"] = "application/json, text/event-stream"
        h["Content-Type"] = "application/json"
        client = new_client(30.seconds)
        begin
          response = client.post(path, headers: h, body: body)
          check_challenge(response.status_code, response.headers)
          unless response.status_code == 202 || response.success?
            raise TransportError.new("server rejected message: HTTP #{response.status_code}", response.status_code, response.body)
          end
        rescue ex : IO::Error | Socket::Error | OpenSSL::SSL::Error
          raise TransportError.new("HTTP request failed: #{ex.message}")
        ensure
          client.close rescue nil
        end
      end

      # Keeps the legacy GET stream for server notifications and requests
      # open, reconnecting (with `Last-Event-ID`) when it drops. A `405`
      # means the server offers no stream.
      # Returns a channel that is closed once the first attempt got its
      # response headers (or failed).
      private def open_stream : Channel(Nil)
        ready = Channel(Nil).new
        unless @session_id
          ready.close
          return ready
        end
        @stream_cancel.try &.close
        cancel = Channel(Nil).new
        @stream_cancel = cancel
        ::spawn do
          state = StreamState.new
          backoff = 1.second
          until cancel.closed?
            client = new_client(nil)
            ::spawn do
              cancel.receive?
              client.close rescue nil
            end
            stop = false
            begin
              h = build_headers(HTTP::Headers.new)
              h["Accept"] = "text/event-stream"
              if id = state.last_event_id
                h["Last-Event-ID"] = id
              end
              client.get(path, headers: h) do |response|
                ready.close unless ready.closed?
                if response.status_code == 405 || response.status_code == 404
                  stop = true
                  next
                end
                next unless response.success?
                backoff = 1.second
                SSEParser.each(response.body_io, max_message_size) do |event|
                  state.last_event_id = event.id if event.id
                  if ms = event.retry
                    state.retry = ms.milliseconds
                  end
                  next if event.data.empty?
                  case message = parse(event.data)
                  when JSONRPC::Notification then dispatch_notification(message)
                  when JSONRPC::Request      then handle_server_request(message)
                  end
                end
              end
            rescue IO::Error | Socket::Error | OpenSSL::SSL::Error | SSEParser::TooLarge
            ensure
              ready.close unless ready.closed?
              client.close rescue nil
            end
            break if stop || cancel.closed? || @session_id.nil?
            select
            when cancel.receive?
              break
            when timeout({state.retry, backoff}.max)
            end
            backoff = {backoff * 2, 30.seconds}.min
          end
        end
        ready
      end

      private def build_headers(extra : HTTP::Headers) : HTTP::Headers
        h = @headers.dup
        extra.each { |k, v| h[k] = v }
        if id = @session_id
          h["Mcp-Session-Id"] = id
        end
        if (version = @legacy_version) && !h.has_key?("MCP-Protocol-Version")
          h["MCP-Protocol-Version"] = version
        end
        if token = @auth.try(&.access_token)
          h["Authorization"] = "Bearer #{token}"
        end
        h
      end

      private def path : String
        p = @uri.path.presence || "/"
        (q = @uri.query) ? "#{p}?#{q}" : p
      end

      private def new_client(timeout : Time::Span?) : HTTP::Client
        client = HTTP::Client.new(@uri, tls: @tls)
        client.connect_timeout = 10.seconds
        if t = timeout
          client.read_timeout = t
        end
        client
      end
    end
  end
end
