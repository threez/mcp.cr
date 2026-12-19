module MCP
  class Client
    # Moves JSON-RPC messages between a `Client` and a server.
    abstract class Transport
      # Called for server notifications that do not belong to the stream of
      # a pending request (stdio, the legacy GET stream).
      property notification_handler : (JSONRPC::Notification ->)? = nil
      # Called for legacy server-to-client requests; returns the response.
      property request_handler : (JSONRPC::Request -> JSONRPC::Response)? = nil
      # Set once the client speaks the modern era, where servers must not
      # send requests; inbound requests are then dropped.
      property? modern : Bool = false
      # Largest accepted message (stdio line or SSE event), in bytes.
      property max_message_size : Int32 = 16 * 1024 * 1024

      # Sends *request* and waits for its response. Notifications that
      # arrive on the request's own stream go to *on_notification*.
      # Closing *cancel* abandons the request (and tells the server).
      abstract def request(request : JSONRPC::Request, headers : HTTP::Headers, timeout : Time::Span,
                           cancel : Channel(Nil)? = nil,
                           on_notification : (JSONRPC::Notification ->)? = nil) : JSONRPC::Response

      # Sends a notification.
      abstract def notify(notification : JSONRPC::Notification, headers : HTTP::Headers) : Nil

      abstract def close : Nil

      # Whether this is the Streamable HTTP transport (headers matter).
      def http? : Bool
        false
      end

      # Called after a legacy `initialize` with the negotiated version.
      def legacy_initialized(version : String) : Nil
      end

      protected def dispatch_notification(notification : JSONRPC::Notification) : Nil
        notification_handler.try &.call(notification)
      rescue ex
        Log.warn(exception: ex) { "notification handler failed" }
      end

      protected def answer(request : JSONRPC::Request) : JSONRPC::Response
        if handler = request_handler
          handler.call(request)
        else
          JSONRPC::Response.new(request.id, nil,
            JSONRPC::ErrorObject.new(ErrorCode::METHOD_NOT_FOUND, "Method not found: #{request.method}"))
        end
      rescue ex : MCP::Error
        JSONRPC::Response.new(request.id, nil, JSONRPC::ErrorObject.new(ex.code, ex.message || "", ex.data))
      rescue ex
        JSONRPC::Response.new(request.id, nil, JSONRPC::ErrorObject.new(ErrorCode::INTERNAL_ERROR, ex.message || "error"))
      end
    end
  end
end
