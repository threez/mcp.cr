module MCP
  class Server
    # Learns about every request a server handles, e.g. to export metrics (see
    # `MCP::PrometheusCollector`). Add it with `Server#add_observer`.
    #
    # The methods run in the fiber of the request, with several threads also at
    # the same time. They must return quickly and must not raise.
    #
    # HTTP requests that are rejected before they reach the server (foreign
    # `Host`, unknown session, malformed JSON) are not observed.
    module Observer
      # How a request or a tool call ended.
      enum Outcome
        Ok
        # A JSON-RPC error, or for tools also a result with `isError`.
        Error
        # The client gave up on it.
        Cancelled
        # Tools only: the client has to send input and call again.
        InputRequired
      end

      # *method* is what the client sent, which can be any text.
      def request_started(method : String) : Nil
      end

      # *error_code* is the JSON-RPC code if *outcome* is `Outcome::Error`.
      def request_finished(method : String, elapsed : Time::Span, outcome : Outcome, error_code : Int32?) : Nil
      end

      # A registered tool was called. Calls of unknown tools are only requests.
      def tool_finished(tool : String, elapsed : Time::Span, outcome : Outcome) : Nil
      end
    end
  end
end
