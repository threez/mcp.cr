module MCP
  # Everything a handler knows about the request it serves.
  #
  # ```
  # tool "deploy" do
  #   call do |args, ctx|
  #     ctx.principal # identity resolved by the transport
  #     ctx.progress(0.5, total: 1.0, message: "halfway")
  #     answer = ctx.elicit(:confirm, "Deploy now?") { boolean :ok, required: true }
  #     next MCP.error_result("declined") unless answer.accepted? && answer["ok"].as_bool
  #     "deployed"
  #   end
  # end
  # ```
  class Context
    getter server : Server
    getter era : Protocol::Era
    getter protocol_version : String
    getter method : String
    getter request_id : RequestId
    getter params : Hash(String, JSON::Any)
    # The client's declared capabilities (per request in the modern era,
    # from `initialize` in the legacy era).
    getter client_capabilities : JSON::Any
    getter client_info : JSON::Any?
    # Identity of the caller as resolved by the transport (for example by
    # `HTTPHandler`'s `principal` proc), or `nil`.
    getter principal : String?
    # The HTTP request, when served over Streamable HTTP.
    getter http_request : HTTP::Request?
    # The legacy session, if any.
    getter session : Server::Session?
    # Free-form state that survives multi round-trip retries (modern era;
    # encrypted and signed, so the client can neither read nor change it).
    getter state = {} of String => JSON::Any

    # :nodoc:
    getter pending_inputs = {} of String => JSON::Any
    # :nodoc:
    getter input_responses = {} of String => JSON::Any
    # :nodoc:
    getter outbound : Server::Outbound
    # :nodoc:
    getter cancel_token : Server::CancelToken

    @log_level : Protocol::LogLevel?
    @last_progress : Float64? = nil

    def initialize(@server : Server, @era : Protocol::Era, @protocol_version : String, @method : String,
                   @request_id : RequestId, @params : Hash(String, JSON::Any),
                   @client_capabilities : JSON::Any, @client_info : JSON::Any?,
                   @log_level : Protocol::LogLevel?, @principal : String?, @http_request : HTTP::Request?,
                   @session : Server::Session?, @outbound : Server::Outbound,
                   @cancel_token : Server::CancelToken)
    end

    def modern? : Bool
      era.modern?
    end

    def legacy? : Bool
      era.legacy?
    end

    # Whether the client cancelled the request (or went away).
    def cancelled? : Bool
      # Closing the response stream cancels a request only in the modern era;
      # for legacy clients a disconnect is not a cancellation.
      @cancel_token.cancelled? || (modern? && @outbound.closed?)
    end

    # Raises `MCP::Cancelled` if the request was cancelled. Call it in long
    # loops to stop work early.
    def check_cancelled! : Nil
      raise Cancelled.new if cancelled?
    end

    # The progress token the client sent, if any.
    def progress_token : JSON::Any?
      token = params["_meta"]?.try(&.as_h?).try(&.[Protocol::META_PROGRESS_TOKEN]?)
      # Only strings and integers are valid tokens.
      token if token && (token.raw.is_a?(String) || token.raw.is_a?(Int64))
    end

    # Reports progress if the client asked for it (sent a progress token).
    # Values that do not increase are dropped, as the spec requires progress
    # to increase monotonically.
    def progress(progress : Number, total : Number? = nil, message : String? = nil) : Nil
      token = progress_token || return
      value = progress.to_f64
      if last = @last_progress
        return if value <= last
      end
      @last_progress = value
      p = {"progressToken" => token, "progress" => number(value)}
      p["total"] = number(total.to_f64) if total
      p["message"] = JSON::Any.new(message) if message
      notify("notifications/progress", p)
    end

    # Sends a log message to the client (deprecated feature, kept for
    # compatibility). In the modern era messages are only sent when the
    # request asked for a log level; in the legacy era the level set with
    # `logging/setLevel` applies.
    def log(level : Protocol::LogLevel, data, logger : String? = nil) : Nil
      return unless server.logging?
      if modern?
        min = @log_level || return
        return if level < min
      elsif min = (@log_level || session.try(&.log_level))
        return if level < min
      end
      p = {"level" => JSON::Any.new(level.wire), "data" => (data.is_a?(JSON::Any) ? data : JSON.parse(data.to_json))}
      p["logger"] = JSON::Any.new(logger) if logger
      notify("notifications/message", p)
    end

    {% for level in %w[debug info notice warning error critical alert emergency] %}
      # Shorthand for `log(:{{ level.id }}, data, logger)`.
      def log_{{ level.id }}(data, logger : String? = nil) : Nil
        log(Protocol::LogLevel::{{ level.capitalize.id }}, data, logger)
      end
    {% end %}

    # The OAuth access token `OAuth::ResourceServer` verified for this
    # request, if any.
    def oauth : OAuth::TokenInfo?
      OAuth.token_info(http_request)
    end

    # Fails the request with `403 insufficient_scope` (so the client can
    # obtain a token with more scopes) unless the token has all *scopes*.
    # Does nothing for requests without OAuth (stdio, unprotected HTTP).
    def require_scopes!(*scopes : String) : Nil
      info = oauth || return
      missing = scopes.to_a - info.scopes
      return if missing.empty?
      raise OAuth::InsufficientScope.new((info.scopes + missing).uniq, http_request.try(&.headers[OAuth::METADATA_HEADER]?))
    end

    # SSE polling (legacy HTTP sessions): ends the live response stream now;
    # the handler keeps running and everything it sends, including the
    # result, is stored for the client to fetch with `Last-Event-ID`.
    # Returns false (and does nothing) when the stream is not resumable.
    def close_stream : Bool
      @outbound.as?(Server::HTTPOutbound).try(&.detach) || false
    end

    # Sends a notification related to this request. Silently dropped once
    # the request was cancelled.
    def notify(method : String, params : Hash(String, JSON::Any)? = nil) : Nil
      return if cancelled?
      @outbound.send(JSONRPC.notification(method, params))
    rescue Server::Closed
      @cancel_token.cancel if modern?
    end

    # Requests inputs from the client and returns the answers.
    #
    # In the modern era (MRTR) this returns immediately when the client has
    # already supplied every answer; otherwise it aborts the handler and the
    # client is asked for the missing inputs, then **retries the whole
    # request**. Handlers must therefore be safe to re-run up to this call:
    # do side effects after it. In the legacy era the requests are sent to
    # the client directly and this blocks until it answers.
    #
    # ```
    # answers = ctx.request_inputs do |b|
    #   b.elicit(:name, "Your name?") { string :name, required: true }
    #   b.roots(:roots)
    # end
    # answers.elicit(:name)["name"].as_s
    # answers.roots(:roots)
    # ```
    def request_inputs(& : InputBatch ->) : InputAnswers
      batch = InputBatch.new(client_capabilities, era, protocol_version)
      yield batch
      answers = {} of String => JSON::Any
      if modern?
        missing = {} of String => JSON::Any
        batch.requests.each do |key, request|
          response = @input_responses[key]?
          if response && batch.valid_response?(key, response)
            answers[key] = response
          else
            missing[key] = request
          end
        end
        unless missing.empty?
          @pending_inputs.merge!(missing)
          raise InputRequired.new
        end
      else
        batch.requests.each do |key, request|
          response = legacy_request(request["method"].as_s, request["params"].as_h)
          unless batch.valid_response?(key, response)
            raise MCP::Error.invalid_params("Client returned an invalid #{request["method"].as_s} result")
          end
          answers[key] = response
        end
      end
      InputAnswers.new(answers)
    end

    # Asks the user to fill in a form. See `request_inputs` for how this
    # behaves in each era.
    def elicit(key : Symbol | String, message : String, schema : Schema | JSON::Any) : Protocol::ElicitResult
      request_inputs(&.elicit(key, message, schema)).elicit(key)
    end

    # :ditto:
    def elicit(key : Symbol | String, message : String, &) : Protocol::ElicitResult
      schema = Schema.new
      with schema yield schema
      elicit(key, message, schema)
    end

    # Asks the user to visit a URL. See `InputBatch#elicit_url`.
    def elicit_url(key : Symbol | String, message : String, url : String) : Protocol::ElicitResult
      request_inputs(&.elicit_url(key, message, url)).elicit(key)
    end

    # Requires an out-of-band URL interaction (OAuth, payment, ...) before
    # the request can proceed. *id* identifies the interaction and must be
    # the same when the request is retried.
    #
    # * 2026-07-28: asked through MRTR (`elicit_url`); returns the answer.
    # * 2025-11-25: raises `-32042` (URL elicitation required) until your
    #   application calls `Server#complete_url_elicitation(id)`; then
    #   returns an accepting result. The client retries after
    #   `notifications/elicitation/complete`.
    # * Older revisions have no URL elicitation: raises -32602.
    def url_elicitation(id : String, message : String, url : String) : Protocol::ElicitResult
      return elicit_url(id, message, url) if modern?
      unless Protocol.at_least?(protocol_version, "2025-11-25") &&
             client_capabilities["elicitation"]?.try(&.as_h?).try(&.has_key?("url"))
        raise MCP::Error.invalid_params("Client does not support URL elicitation")
      end
      return Protocol::ElicitResult.accept if server.url_elicitation_completed?(id)
      server.track_url_elicitation(id, session)
      data = JSON::Any.new({"elicitations" => JSON::Any.new([JSON::Any.new({
        "mode"          => JSON::Any.new("url"),
        "message"       => JSON::Any.new(message),
        "url"           => JSON::Any.new(url),
        "elicitationId" => JSON::Any.new(id),
      })])})
      raise MCP::Error.new(ErrorCode::URL_ELICITATION_REQUIRED, "URL elicitation required", data)
    end

    # Asks the client's LLM to complete *prompt*. See `InputBatch#sample`.
    def sample(key : Symbol | String, prompt : String, *, max_tokens : Int32, system_prompt : String? = nil,
               temperature : Float64? = nil, tools : Array(Protocol::Tool)? = nil,
               tool_choice : String? = nil) : SamplingResult
      request_inputs(&.sample(key, prompt, max_tokens: max_tokens, system_prompt: system_prompt,
        temperature: temperature, tools: tools, tool_choice: tool_choice)).sample(key)
    end

    # Asks the client for its roots.
    def roots(key : Symbol | String = :roots) : Array(Protocol::Root)
      request_inputs(&.roots(key)).roots(key)
    end

    private def legacy_request(method : String, params : Hash(String, JSON::Any)) : JSON::Any
      check_cancelled!
      # If the response stream is gone (legacy HTTP), fall back to the
      # session stream.
      target = @outbound.closed? ? (session.try(&.stream) || @outbound) : @outbound
      server.pending.request(target, method, params, server.input_timeout, @cancel_token)
    rescue Server::Closed
      @cancel_token.cancel
      raise Cancelled.new
    end

    private def number(value : Float64) : JSON::Any
      value == value.round && value.abs < 9.0e15 ? JSON::Any.new(value.to_i64) : JSON::Any.new(value)
    end
  end
end
