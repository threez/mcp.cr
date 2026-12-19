module MCP
  class Server
    # State of a legacy-era peer, established by `initialize`: a stdio
    # connection or an HTTP session (`Mcp-Session-Id`).
    class Session
      getter id : String?
      property protocol_version : String = Protocol::LATEST_LEGACY
      property client_capabilities : JSON::Any = JSON::Any.new({} of String => JSON::Any)
      property client_info : JSON::Any? = nil
      property? initialized : Bool = false
      # The era a stdio connection is locked to by its first request.
      property era : Protocol::Era? = nil
      property log_level : Protocol::LogLevel? = nil
      getter subscriptions = Set(String).new
      # Channel for notifications not related to a request (list changes,
      # resource updates): the stdio output or the HTTP GET stream.
      property stream : Outbound? = nil
      getter principal : String?
      @last_seen : Time

      def initialize(@id : String? = nil, @principal : String? = nil)
        @last_seen = Time.utc
      end

      def touch : Nil
        @last_seen = Time.utc
      end

      def idle : Time::Span
        Time.utc - @last_seen
      end

      # Sends an unsolicited notification on the session stream, if open.
      def notify(message : String) : Nil
        return unless s = stream
        s.send(message)
      rescue Closed
        @stream = nil if @stream.same?(s)
      end
    end

    # In-memory store of legacy HTTP sessions with idle expiry.
    class SessionStore
      getter idle_timeout : Time::Span

      def initialize(@idle_timeout : Time::Span = 1.hour, @max_sessions : Int32 = 10_000)
        @sessions = {} of String => Session
        @mutex = Mutex.new
      end

      # Creates a session, or returns `nil` when the store is full (existing
      # sessions are never evicted for new ones).
      def create(principal : String? = nil) : Session?
        @mutex.synchronize do
          sweep
          return if @sessions.size >= @max_sessions
          id = Random::Secure.urlsafe_base64(24)
          session = Session.new(id, principal)
          @sessions[id] = session
          session
        end
      end

      def []?(id : String) : Session?
        @mutex.synchronize do
          session = @sessions[id]?
          return unless session
          if session.idle > @idle_timeout
            @sessions.delete(id)
            return
          end
          session.touch
          session
        end
      end

      def delete(id : String) : Session?
        @mutex.synchronize { @sessions.delete(id) }
      end

      def each(& : Session ->) : Nil
        @mutex.synchronize { @sessions.values }.each { |s| yield s }
      end

      def size : Int32
        @mutex.synchronize { @sessions.size }
      end

      private def sweep : Nil
        @sessions.reject! { |_, s| s.idle > @idle_timeout }
      end
    end

    # Correlates server-to-client requests (legacy era) with their responses.
    class PendingRequests
      def initialize
        @pending = {} of String => Channel(JSONRPC::Response)
        @mutex = Mutex.new
      end

      # Sends a request on *outbound* and waits for the response.
      def request(outbound : Outbound, method : String, params : Hash(String, JSON::Any),
                  timeout : Time::Span, cancel : CancelToken? = nil) : JSON::Any
        id = "mcp-cr-#{Random::Secure.hex(12)}"
        channel = Channel(JSONRPC::Response).new(1)
        @mutex.synchronize { @pending[id] = channel }
        begin
          outbound.send(JSONRPC.request(id, method, params))
          done = cancel.try(&.done) || Channel(Nil).new
          select
          when response = channel.receive
            if err = response.error
              raise MCP::Error.new(err.code, "Client returned an error for #{method}: #{err.message}", err.data)
            end
            response.result || JSON::Any.new({} of String => JSON::Any)
          when done.receive?
            cancel_remote(outbound, id, "request cancelled")
            raise Cancelled.new
          when timeout(timeout)
            cancel_remote(outbound, id, "timeout")
            raise MCP::Error.internal("Timed out waiting for the client to answer #{method}")
          end
        ensure
          @mutex.synchronize { @pending.delete(id) }
        end
      end

      # Tells the client to stop working on an abandoned request.
      private def cancel_remote(outbound : Outbound, id : String, reason : String) : Nil
        outbound.send(JSONRPC.notification("notifications/cancelled",
          {"requestId" => JSON::Any.new(id), "reason" => JSON::Any.new(reason)}))
      rescue Closed
      end

      # Delivers a response. Returns false for unknown ids.
      def resolve(response : JSONRPC::Response) : Bool
        id = response.id
        return false unless id.is_a?(String)
        channel = @mutex.synchronize { @pending[id]? }
        return false unless channel
        select
        when channel.send(response)
        else
        end
        true
      end
    end
  end
end
