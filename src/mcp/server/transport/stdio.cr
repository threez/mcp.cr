lib LibC
  fun dup(fd : Int) : Int
end

module MCP
  # Serves a `Server` over newline-delimited JSON-RPC on a pair of IOs
  # (stdin/stdout by default). Works for any stream: pipes, Unix sockets,
  # TCP connections.
  #
  # Every request runs in its own fiber, so a slow tool does not block
  # others; `notifications/cancelled` stops a request. The transport returns
  # when the input reaches EOF.
  class StdioTransport
    # Largest accepted message (one line), in bytes.
    DEFAULT_MAX_MESSAGE_SIZE = 4 * 1024 * 1024
    # Largest accepted JSON-RPC batch (2025-03-26 only).
    MAX_BATCH_SIZE = 100

    getter server : Server

    def initialize(@server : Server, @input : IO = STDIN, @output : IO = STDOUT,
                   @principal : String? = nil, @shutdown_timeout : Time::Span = 2.seconds,
                   @max_message_size : Int32 = DEFAULT_MAX_MESSAGE_SIZE)
      # Keyed by the id's string form so `7` and `"7"` correlate.
      @inflight = {} of String => Server::CancelToken
      @listens = Set(String).new
      @mutex = Mutex.new
    end

    # Reads messages until EOF.
    def run : Nil
      outbound = Server::IOOutbound.new(@output)
      session = Server::Session.new(nil, @principal)
      wg = WaitGroup.new
      begin
        while line = read_line
          if line.is_a?(Symbol)
            send(outbound, JSONRPC.error(nil, MCP::Error.new(ErrorCode::INVALID_REQUEST,
              "Message exceeds #{@max_message_size} bytes")))
            next
          end
          line = line.strip
          next if line.empty?
          handle_line(line, outbound, session, wg)
        end
      rescue ex : IO::Error
        Log.debug { "input closed: #{ex.message}" }
      ensure
        # Requests already read still get their answers; open subscriptions
        # end now, and whatever still runs after the grace period is
        # cancelled.
        @mutex.synchronize { @listens.each { |id| @inflight[id]?.try &.cancel } }
        unless wait(wg, @shutdown_timeout)
          @mutex.synchronize { @inflight.each_value(&.cancel) }
          wait(wg, 500.milliseconds)
        end
        server.unregister_connection(session)
      end
    end

    private def handle_line(line : String, outbound : Server::IOOutbound, session : Server::Session, wg : WaitGroup) : Nil
      message = begin
        JSONRPC.parse(line)
      rescue ex : MCP::Error
        send(outbound, JSONRPC.error(ex.request_id, ex))
        return
      end

      case message
      when Array(JSONRPC::Message)
        handle_batch(message, outbound, session, wg)
      when JSONRPC::Request
        token = register(message.id)
        @mutex.synchronize { @listens << message.id.to_s } if message.method == "subscriptions/listen"
        wg.spawn do
          reply = handle_request(message, outbound, session, token)
          send(outbound, reply) if reply
        end
      when JSONRPC::Notification
        handle_notification(message, outbound, session)
      when JSONRPC::Response
        server.handle_response(message)
      end
    end

    # Batches are part of 2025-03-26 only; requests are answered with one
    # array once all of them finished.
    private def handle_batch(messages : Array(JSONRPC::Message), outbound, session, wg) : Nil
      if error = batch_error(messages, session)
        send(outbound, JSONRPC.error(nil, error))
        return
      end
      requests = messages.select(JSONRPC::Request)
      messages.each do |m|
        case m
        when JSONRPC::Notification then handle_notification(m, outbound, session)
        when JSONRPC::Response     then server.handle_response(m)
        end
      end
      return if requests.empty?
      tokens = requests.map { |r| register(r.id) }
      wg.spawn do
        channel = Channel(String?).new(requests.size)
        requests.each_with_index do |request, i|
          spawn { channel.send(handle_request(request, outbound, session, tokens[i])) }
        end
        replies = Array(String?).new(requests.size) { channel.receive }.compact
        send(outbound, "[#{replies.join(",")}]") unless replies.empty?
      end
    end

    private def handle_request(request : JSONRPC::Request, outbound : Server::IOOutbound,
                               session : Server::Session, token : Server::CancelToken) : String?
      peer = Server::Peer.new(Server::TransportKind::Stdio, outbound, token, session, @principal)
      reply = server.handle_request(request, peer)
      token.cancelled? ? nil : reply.body
    ensure
      @mutex.synchronize do
        if @inflight[request.id.to_s]?.same?(token)
          @inflight.delete(request.id.to_s)
          @listens.delete(request.id.to_s)
        end
      end
    end

    private def handle_notification(notification : JSONRPC::Notification, outbound, session) : Nil
      if id = Server.cancelled_id(notification)
        @mutex.synchronize { @inflight[id.to_s]? }.try &.cancel
        return
      end
      server.handle_notification(notification, Server::Peer.new(Server::TransportKind::Stdio, outbound,
        Server::CancelToken.new, session, @principal))
    end

    private def register(id : RequestId) : Server::CancelToken
      token = Server::CancelToken.new
      @mutex.synchronize { @inflight[id.to_s] = token }
      token
    end

    # Batches exist only in 2025-03-26, are capped, and may not carry
    # `initialize`.
    private def batch_error(messages : Array(JSONRPC::Message), session : Server::Session) : MCP::Error?
      unless session.initialized? && session.protocol_version == "2025-03-26"
        return MCP::Error.invalid_request("JSON-RPC batches are only supported by protocol version 2025-03-26")
      end
      if messages.size > MAX_BATCH_SIZE
        return MCP::Error.invalid_request("Batch exceeds #{MAX_BATCH_SIZE} messages")
      end
      if messages.any? { |m| m.is_a?(JSONRPC::Request) && m.method == "initialize" }
        return MCP::Error.invalid_request("initialize must not be part of a batch")
      end
      nil
    end

    # Reads one line; `:too_large` (after skipping the rest of the line) when
    # it exceeds the size limit, `nil` at EOF.
    private def read_line : String | Symbol?
      line = @input.gets('\n', @max_message_size + 1) || return
      return line if line.ends_with?('\n') || line.bytesize <= @max_message_size
      while rest = @input.gets('\n', 65_536)
        break if rest.ends_with?('\n')
      end
      :too_large
    end

    private def send(outbound : Server::IOOutbound, message : String) : Nil
      outbound.send(message)
    rescue Server::Closed
      Log.debug { "output closed" }
    end

    # Waits for running requests; false on timeout.
    private def wait(wg : WaitGroup, limit : Time::Span) : Bool
      done = Channel(Nil).new
      spawn do
        wg.wait
        done.close
      end
      select
      when done.receive?
        true
      when timeout(limit)
        Log.warn { "requests still running at shutdown" }
        false
      end
    end
  end

  class Server
    # Serves this server on stdin/stdout until stdin is closed.
    #
    # With *protect_stdout* (the default) the process's file descriptor 1 is
    # redirected to stderr after the protocol stream was duplicated, so a
    # stray `puts` in application code cannot corrupt the protocol.
    def run_stdio(input : IO = STDIN, output : IO = STDOUT, *, protect_stdout : Bool = true,
                  principal : String? = nil) : Nil
      if protect_stdout && output.same?(STDOUT)
        STDOUT.flush
        fd = LibC.dup(STDOUT.fd)
        raise IO::Error.from_errno("dup") if fd < 0
        protocol = IO::FileDescriptor.new(fd)
        protocol.sync = false
        STDOUT.reopen(STDERR)
        output = protocol
      end
      StdioTransport.new(self, input, output, principal).run
    ensure
      close
    end
  end
end
