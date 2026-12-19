module MCP
  class Server
    # Raised when writing to a peer that has gone away.
    class Closed < Exception
    end

    # A one-way channel to the peer. Each request gets one for its related
    # notifications (progress, log messages and, in the legacy era,
    # server-to-client requests); legacy sessions also keep one for
    # unsolicited notifications.
    abstract class Outbound
      # Sends one serialized JSON-RPC message. Raises `Closed` if the peer is
      # gone.
      abstract def send(message : String) : Nil

      # Sends a keep-alive (an SSE comment on HTTP). Raises `Closed` if the
      # peer is gone.
      def keepalive : Nil
      end

      # Whether the peer is known to be gone.
      def closed? : Bool
        false
      end
    end

    # Writes newline-delimited messages to an IO (the stdio transport).
    class IOOutbound < Outbound
      def initialize(@io : IO, @mutex : Mutex = Mutex.new)
        @closed = false
      end

      def send(message : String) : Nil
        raise Closed.new("output closed") if @closed
        # JSON never contains raw newlines; this guards the framing anyway.
        line = message.includes?('\n') ? message.gsub('\n', ' ') : message
        @mutex.synchronize do
          @io << line << '\n'
          @io.flush
        end
      rescue ex : IO::Error
        @closed = true
        raise Closed.new(ex.message)
      end

      def closed? : Bool
        @closed
      end
    end

    # Discards everything (used when there is no channel to the peer).
    class NullOutbound < Outbound
      def send(message : String) : Nil
      end
    end

    # Collects messages in memory (useful in tests).
    class MemoryOutbound < Outbound
      getter messages = [] of String

      def send(message : String) : Nil
        @messages << message
      end
    end

    # Cancellation flag for one in-flight request.
    class CancelToken
      getter done = Channel(Nil).new
      @cancelled = Atomic(Bool).new(false)

      def cancel : Nil
        return if @cancelled.swap(true)
        @done.close
      end

      def cancelled? : Bool
        @cancelled.get
      end
    end
  end
end
