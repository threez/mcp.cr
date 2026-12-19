module MCP
  class Server
    # An open `subscriptions/listen` stream (modern era).
    class Listener
      getter id : RequestId
      getter outbound : Outbound
      getter? tools : Bool
      getter? prompts : Bool
      getter? resources : Bool
      getter uris : Set(String)
      # Closed by the server to end the subscription gracefully.
      getter closing = Channel(Nil).new
      @closed = Atomic(Bool).new(false)

      def initialize(@id : RequestId, @outbound : Outbound, @tools : Bool, @prompts : Bool,
                     @resources : Bool, @uris : Set(String))
      end

      # Sends a notification tagged with this subscription's id.
      def notify(method : String, params : Hash(String, JSON::Any) = {} of String => JSON::Any) : Nil
        p = params.dup
        p["_meta"] = JSON::Any.new({Protocol::META_SUBSCRIPTION_ID => JSON::Any.new(id)})
        @outbound.send(JSONRPC.notification(method, p))
      rescue Closed
        # The transport noticed the disconnect; the listen handler cleans up.
      end

      def close : Nil
        return if @closed.swap(true)
        @closing.close
      end
    end

    # The set of open listeners.
    class Subscriptions
      def initialize
        @listeners = [] of Listener
        @mutex = Mutex.new
      end

      def add(listener : Listener) : Nil
        @mutex.synchronize { @listeners << listener }
      end

      def remove(listener : Listener) : Nil
        @mutex.synchronize { @listeners.delete(listener) }
      end

      def size : Int32
        @mutex.synchronize { @listeners.size }
      end

      def each(& : Listener ->) : Nil
        @mutex.synchronize { @listeners.dup }.each { |l| yield l }
      end

      # Ends every subscription gracefully.
      def close_all : Nil
        each(&.close)
      end
    end
  end
end
