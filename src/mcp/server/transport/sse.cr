module MCP
  class Server
    # The outbound channel of one HTTP response. It starts undecided and
    # switches the response to `text/event-stream` on the first message, so
    # requests without progress or log output are answered with plain JSON.
    #
    # With an `EventStore` (legacy sessions) the stream is *resumable*:
    # every event gets an id and is stored, so a client whose connection
    # dropped can fetch the rest with `GET` + `Last-Event-ID`. A dropped
    # connection then does not stop the stream: events keep being stored.
    class HTTPOutbound < Outbound
      getter? streaming : Bool = false
      # The stored stream, once SSE started on a resumable outbound.
      getter stream : EventStore::Stream? = nil

      @store : EventStore?
      @session_id : String?

      # *priming*: send an initial event with an id (and the *retry* hint)
      # so the client can resume even before the first message (2025-11-25).
      def initialize(@response : HTTP::Server::Response, @store : EventStore? = nil, @session_id : String? = nil,
                     @priming : Bool = false, @retry : Time::Span = 1.second)
        @mutex = Mutex.new
        @closed = false   # finished, or (non-resumable) the peer is gone
        @detached = false # resumable: no live connection, events are only stored
      end

      def resumable? : Bool
        !@store.nil? && !@session_id.nil?
      end

      # Switches to SSE now (for streams that must open immediately).
      def start_stream : Nil
        @mutex.synchronize do
          raise Closed.new("response closed") if @closed
          start_stream_unlocked
        end
      end

      def send(message : String) : Nil
        @mutex.synchronize do
          raise Closed.new("response closed") if @closed
          start_stream_unlocked
          if (store = @store) && (stream = @stream)
            id = store.append(stream, message)
            write_live(message, id)
          else
            write_event(message)
          end
        end
      end

      def keepalive : Nil
        @mutex.synchronize do
          raise Closed.new("response closed") if @closed
          return if !@streaming || @detached
          begin
            @response << ":\r\n\r\n"
            @response.flush
          rescue ex : IO::Error | HTTP::Server::ClientError
            if resumable?
              @detached = true
            else
              @closed = true
              raise Closed.new(ex.message)
            end
          end
        end
      end

      def closed? : Bool
        @closed
      end

      # Ends the live response now but keeps storing events (SSE polling:
      # the client resumes with `Last-Event-ID`). Returns false when the
      # stream is not resumable.
      def detach : Bool
        @mutex.synchronize do
          return false if !resumable? || @closed
          start_stream_unlocked
          @detached = true
          @response.close rescue nil
          true
        end
      end

      # Writes the final reply: an SSE event when streaming, otherwise a JSON
      # body with *status*. Returns false if the client is gone (and, for a
      # resumable stream, the reply could only be stored).
      def finish(body : String, status : Int32 = 200) : Bool
        @mutex.synchronize do
          return false if @closed
          @closed = true
          if @streaming
            if (store = @store) && (stream = @stream)
              id = store.append(stream, body)
              write_live(body, id)
              store.finish(stream)
              !@detached
            else
              write_event(body)
              true
            end
          else
            @response.status_code = status
            @response.content_type = "application/json"
            @response.print body
            true
          end
        end
      rescue Closed | IO::Error | HTTP::Server::ClientError
        @closed = true
        false
      end

      # Marks the outbound as finished without writing.
      def close : Nil
        @mutex.synchronize do
          @closed = true
          if (store = @store) && (stream = @stream)
            store.finish(stream)
          end
        end
      end

      # Writes an already stored event (replay).
      def replay(message : String, id : String) : Nil
        @mutex.synchronize do
          start_stream_unlocked
          write_event(message, id)
        end
      end

      private def start_stream_unlocked : Nil
        return if @streaming
        @streaming = true
        if (store = @store) && (session_id = @session_id)
          @stream = store.open(session_id)
        end
        @response.status_code = 200
        @response.headers["Content-Type"] = "text/event-stream"
        @response.headers["Cache-Control"] = "no-cache, no-transform"
        @response.headers["X-Accel-Buffering"] = "no"
        begin
          if @priming && (stream = @stream)
            @response << "id: " << stream.id << "_0\nretry: " << @retry.total_milliseconds.to_i64 << "\ndata: \n\n"
          end
          @response.flush
        rescue ex : IO::Error | HTTP::Server::ClientError
          if resumable?
            @detached = true
          else
            @closed = true
            raise Closed.new(ex.message)
          end
        end
      end

      # Writes a stored event if the connection is still there.
      private def write_live(message : String, id : String) : Nil
        return if @detached
        write_event(message, id)
      rescue Closed
        @detached = true
      end

      private def write_event(data : String, id : String? = nil) : Nil
        @response << "id: " << id << '\n' if id
        @response << "event: message\n"
        data.each_line(chomp: true) { |line| @response << "data: " << line << '\n' }
        @response << '\n'
        @response.flush
      rescue ex : IO::Error | HTTP::Server::ClientError
        @closed = true unless resumable?
        raise Closed.new(ex.message)
      end
    end
  end
end
