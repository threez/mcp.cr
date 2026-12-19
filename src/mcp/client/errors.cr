module MCP
  class Client
    # Base class of client-side failures that are not JSON-RPC errors
    # (those raise `MCP::Error`).
    class ClientError < Exception
    end

    # The transport failed: connection refused, server exited, unexpected
    # HTTP status, malformed response.
    class TransportError < ClientError
      # HTTP status, if any.
      getter status : Int32?
      getter body : String?

      def initialize(message : String, @status : Int32? = nil, @body : String? = nil)
        super(message)
      end
    end

    # The server did not answer in time.
    class TimeoutError < ClientError
    end

    # The legacy HTTP session expired (`404`); reconnect.
    class SessionExpired < TransportError
    end
  end
end
