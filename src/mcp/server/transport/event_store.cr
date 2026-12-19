module MCP
  class Server
    # Keeps the events of legacy (2025-era) SSE response streams so a client
    # can resume a dropped stream with `Last-Event-ID`.
    #
    # Event ids have the form `<stream id>_<sequence>`; a replay only ever
    # returns events of the stream the id belongs to, and only to the
    # session that owns it. Streams are kept for `ttl` after they finished
    # and hold at most `max_events` events.
    class EventStore
      # One response stream.
      class Stream
        getter id : String
        getter session_id : String
        getter events = [] of {Int64, String}
        getter? finished : Bool = false
        getter finished_at : Time? = nil
        @waiters = [] of Channel(Nil)

        def initialize(@id : String, @session_id : String)
        end

        # Appends a message and returns its event id.
        def append(message : String, max_events : Int32) : String
          seq = (events.last?.try(&.[0]) || 0_i64) + 1
          events << {seq, message}
          events.shift if events.size > max_events
          wake
          "#{id}_#{seq}"
        end

        def finish : Nil
          @finished = true
          @finished_at = Time.utc
          wake
        end

        # Events after sequence *after*, as `{event id, message}`.
        def events_after(after : Int64) : Array({String, String})
          events.select { |(seq, _)| seq > after }.map { |(seq, msg)| {"#{id}_#{seq}", msg} }
        end

        # A channel closed on the next append or finish.
        def waiter : Channel(Nil)
          channel = Channel(Nil).new
          @waiters << channel
          channel
        end

        private def wake : Nil
          @waiters.each(&.close)
          @waiters.clear
        end
      end

      getter ttl : Time::Span
      getter max_events : Int32

      def initialize(@ttl : Time::Span = 5.minutes, @max_events : Int32 = 1000, @max_streams : Int32 = 10_000)
        @streams = {} of String => Stream
        @mutex = Mutex.new
      end

      def open(session_id : String) : Stream
        @mutex.synchronize do
          sweep
          if @streams.size >= @max_streams
            oldest = @streams.values.min_by { |s| s.finished_at || Time.utc }
            @streams.delete(oldest.id)
          end
          stream = Stream.new(Random::Secure.hex(12), session_id)
          @streams[stream.id] = stream
          stream
        end
      end

      def append(stream : Stream, message : String) : String
        @mutex.synchronize { stream.append(message, @max_events) }
      end

      def finish(stream : Stream) : Nil
        @mutex.synchronize { stream.finish }
      end

      # Resolves `Last-Event-ID` for *session_id*: the stream and the
      # sequence to resume after, or `nil` if unknown or foreign.
      def resolve(event_id : String, session_id : String) : {Stream, Int64}?
        stream_id, _, seq = event_id.rpartition('_')
        number = seq.to_i64? || return
        @mutex.synchronize do
          sweep
          stream = @streams[stream_id]? || return
          return unless stream.session_id == session_id
          {stream, number}
        end
      end

      # Events after *after* plus a waiter for more (atomically).
      def poll(stream : Stream, after : Int64) : {Array({String, String}), Channel(Nil)?}
        @mutex.synchronize do
          events = stream.events_after(after)
          {events, stream.finished? ? nil : stream.waiter}
        end
      end

      # Drops the streams of a session.
      def drop_session(session_id : String) : Nil
        @mutex.synchronize { @streams.reject! { |_, s| s.session_id == session_id } }
      end

      private def sweep : Nil
        now = Time.utc
        @streams.reject! { |_, s| (at = s.finished_at) && now - at > @ttl }
      end
    end
  end
end
