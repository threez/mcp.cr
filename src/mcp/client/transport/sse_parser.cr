module MCP
  class Client
    # Incremental parser for `text/event-stream` (WHATWG semantics).
    class SSEParser
      # Raised when one event exceeds the size limit.
      class TooLarge < Exception
      end

      # `retry` is the reconnection delay the server asked for, if any.
      record Event, event : String, data : String, id : String?, retry : Int32?

      # Reads events from *io* until EOF, yielding each complete event. An
      # unterminated event at EOF is discarded.
      def self.each(io : IO, max_size : Int32 = 16 * 1024 * 1024, & : Event ->) : Nil
        data = [] of String
        size = 0
        event = "message"
        id = nil
        retry = nil
        meta_seen = false # an id or retry field in the current block
        while line = io.gets('\n', max_size + 2, chomp: true)
          raise TooLarge.new("SSE line exceeds #{max_size} bytes") if line.bytesize > max_size
          line = line.rchop('\r')
          if line.empty?
            if !data.empty? || meta_seen
              yield Event.new(event, data.join('\n'), id, retry)
            end
            data.clear
            size = 0
            event = "message"
            retry = nil
            meta_seen = false
            next
          end
          next if line.starts_with?(':')
          field, colon, value = line.partition(':')
          value = value.lchop(' ') unless colon.empty?
          case field
          when "data"
            size += value.bytesize
            raise TooLarge.new("SSE event exceeds #{max_size} bytes") if size > max_size
            data << value
          when "event" then event = value
          when "id"
            id = value unless value.includes?('\0')
            meta_seen = true
          when "retry"
            retry = value.to_i? if value.each_char.all?(&.ascii_number?)
            meta_seen = true
          end
        end
      end
    end
  end
end
