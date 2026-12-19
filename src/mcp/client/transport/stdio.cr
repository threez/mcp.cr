module MCP
  class Client
    # Newline-delimited JSON-RPC over a pair of IOs, usually the pipes of a
    # server subprocess (`StdioTransport.spawn`).
    class StdioTransport < Transport
      getter process : Process?

      # Launches *command* and talks to it over its stdin/stdout. The
      # server's stderr is passed through to ours.
      def self.spawn(command : String, args : Array(String) = [] of String, *,
                     env : Process::Env = nil, chdir : String? = nil) : StdioTransport
        process = begin
          Process.new(command, args, env: env, chdir: chdir, input: :pipe, output: :pipe, error: :inherit)
        rescue ex : IO::Error | File::Error
          raise TransportError.new("cannot start #{command}: #{ex.message}")
        end
        new(process.output, process.input, process)
      end

      def initialize(@reader : IO, @writer : IO, @process : Process? = nil)
        # Keyed by the id's string form so `7` and `"7"` correlate.
        @pending = {} of String => Channel(JSONRPC::Response)
        @mutex = Mutex.new
        @write_mutex = Mutex.new
        @closed = false
        ::spawn { read_loop }
      end

      def request(request : JSONRPC::Request, headers : HTTP::Headers, timeout : Time::Span,
                  cancel : Channel(Nil)? = nil,
                  on_notification : (JSONRPC::Notification ->)? = nil) : JSONRPC::Response
        channel = Channel(JSONRPC::Response).new(1)
        @mutex.synchronize do
          raise TransportError.new("connection closed") if @closed
          @pending[request.id.to_s] = channel
        end
        begin
          write(request.to_json)
          cancelled = cancel || Channel(Nil).new
          select
          when response = channel.receive?
            response || raise TransportError.new("server closed the connection")
          when cancelled.receive?
            # `initialize` must never be cancelled.
            send_cancel(request.id, "cancelled by client") unless request.method == "initialize"
            raise Cancelled.new
          when timeout(timeout)
            send_cancel(request.id, "timeout") unless request.method == "initialize"
            raise TimeoutError.new("#{request.method} timed out after #{timeout}")
          end
        ensure
          @mutex.synchronize { @pending.delete(request.id.to_s) }
        end
      end

      def notify(notification : JSONRPC::Notification, headers : HTTP::Headers) : Nil
        write(notification.to_json)
      end

      # Closes stdin, waits for the process to exit and terminates it if it
      # does not.
      #
      # Processes the server started are terminated too: their pids are
      # recorded (with `pgrep -P`, when available) before shutdown begins,
      # and any of them still alive after the server exited get SIGTERM and
      # then SIGKILL.
      def close(grace : Time::Span = 2.seconds) : Nil
        @mutex.synchronize { @closed = true }
        process = @process
        descendants = process ? StdioTransport.descendants(process.pid) : [] of Int64
        @writer.close rescue nil
        return unless process
        done = Channel(Nil).new
        ::spawn do
          process.wait rescue nil
          done.close
        end
        select
        when done.receive?
        when timeout(grace)
          process.terminate rescue nil
          select
          when done.receive?
          when timeout(grace)
            process.terminate(graceful: false) rescue nil
          end
        end
        StdioTransport.reap(descendants, grace)
      end

      # All descendants of *pid* (children first, recursively). Empty when
      # `pgrep` is not available.
      def self.descendants(pid : Int64) : Array(Int64)
        output = IO::Memory.new
        status = Process.run("pgrep", ["-P", pid.to_s], output: output, error: Process::Redirect::Close)
        return [] of Int64 unless status.success?
        children = output.to_s.split.compact_map(&.to_i64?)
        children + children.flat_map { |c| descendants(c) }
      rescue IO::Error | File::Error
        [] of Int64
      end

      # Terminates the still-running *pids*, escalating to SIGKILL.
      protected def self.reap(pids : Array(Int64), grace : Time::Span) : Nil
        alive = pids.select { |pid| Process.exists?(pid) }
        return if alive.empty?
        alive.each { |pid| Process.signal(Signal::TERM, pid) rescue nil }
        deadline = Time.instant + grace
        while Time.instant < deadline && alive.any? { |pid| Process.exists?(pid) }
          sleep 20.milliseconds
        end
        alive.each { |pid| Process.signal(Signal::KILL, pid) rescue nil if Process.exists?(pid) }
      end

      private def send_cancel(id : RequestId, reason : String) : Nil
        params = {"requestId" => JSON::Any.new(id), "reason" => JSON::Any.new(reason)}
        write(JSONRPC.notification("notifications/cancelled", params))
      rescue TransportError
      end

      private def write(message : String) : Nil
        @write_mutex.synchronize do
          @writer << message << '\n'
          @writer.flush
        end
      rescue ex : IO::Error
        raise TransportError.new("write failed: #{ex.message}")
      end

      private def read_loop : Nil
        while line = @reader.gets('\n', max_message_size + 1, chomp: true)
          if line.bytesize > max_message_size
            Log.warn { "server message exceeds #{max_message_size} bytes; closing" }
            break
          end
          next if line.strip.empty?
          message = begin
            JSONRPC.parse(line)
          rescue ex : MCP::Error
            Log.warn { "invalid message from server: #{ex.message}" }
            next
          end
          messages = message.is_a?(Array) ? message : [message]
          messages.each { |m| route(m) }
        end
      rescue ex : IO::Error
        Log.debug { "server output closed: #{ex.message}" }
      ensure
        channels = @mutex.synchronize do
          @closed = true
          @pending.values
        end
        channels.each(&.close)
      end

      private def route(message : JSONRPC::Message) : Nil
        case message
        when JSONRPC::Response
          id = message.id
          channel = id ? @mutex.synchronize { @pending[id.to_s]? } : nil
          if channel
            channel.send(message)
          else
            Log.debug { "response for unknown request #{id.inspect}" }
          end
        when JSONRPC::Notification
          dispatch_notification(message)
        when JSONRPC::Request
          if modern?
            Log.warn { "dropping server request #{message.method}: not allowed in the modern era" }
            return
          end
          ::spawn do
            write(answer(message).to_json)
          rescue TransportError
          end
        end
      end
    end
  end
end
