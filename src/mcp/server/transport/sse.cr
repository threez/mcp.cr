module MCP
  class Server
    # The outbound channel of one HTTP response. It starts undecided and
    # switches the response to `text/event-stream` on the first message, so
    # requests without progress or log output are answered with plain JSON.
    class HTTPOutbound < Outbound
      getter? streaming : Bool = false

      def initialize(@response : HTTP::Server::Response)
        @mutex = Mutex.new
        @closed = false
      end

      # Switches to SSE now (for streams that must open immediately).
      def start_stream : Nil
        @mutex.synchronize { start_stream_unlocked }
      end

      def send(message : String) : Nil
        @mutex.synchronize do
          raise Closed.new("response closed") if @closed
          start_stream_unlocked
          write_event(message)
        end
      end

      def keepalive : Nil
        @mutex.synchronize do
          raise Closed.new("response closed") if @closed
          return unless @streaming
          begin
            @response << ":\r\n\r\n"
            @response.flush
          rescue ex : IO::Error | HTTP::Server::ClientError
            @closed = true
            raise Closed.new(ex.message)
          end
        end
      end

      def closed? : Bool
        @closed
      end

      # Writes the final reply: an SSE event when streaming, otherwise a JSON
      # body with *status*. Returns false if the client is gone.
      def finish(body : String, status : Int32 = 200) : Bool
        @mutex.synchronize do
          return false if @closed
          if @streaming
            write_event(body)
          else
            @response.status_code = status
            @response.content_type = "application/json"
            @response.print body
          end
          @closed = true
          true
        end
      rescue Closed | IO::Error | HTTP::Server::ClientError
        @closed = true
        false
      end

      # Marks the outbound as finished without writing.
      def close : Nil
        @mutex.synchronize { @closed = true }
      end

      private def start_stream_unlocked : Nil
        return if @streaming
        @streaming = true
        @response.status_code = 200
        @response.headers["Content-Type"] = "text/event-stream"
        @response.headers["Cache-Control"] = "no-cache, no-transform"
        @response.headers["X-Accel-Buffering"] = "no"
        begin
          @response.flush
        rescue ex : IO::Error | HTTP::Server::ClientError
          @closed = true
          raise Closed.new(ex.message)
        end
      end

      private def write_event(data : String) : Nil
        @response << "event: message\n"
        data.each_line(chomp: true) { |line| @response << "data: " << line << '\n' }
        @response << '\n'
        @response.flush
      rescue ex : IO::Error | HTTP::Server::ClientError
        @closed = true
        raise Closed.new(ex.message)
      end
    end
  end
end
