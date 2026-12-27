module MCP
  # Raised (internally) when a request was cancelled by the client.
  class Cancelled < Exception
    def initialize(message = "request cancelled")
      super
    end
  end

  # Raised (internally) by `Context#request_inputs` in the modern era when
  # the client still has to provide inputs. The dispatcher turns it into an
  # `InputRequiredResult`. Do not rescue it in handlers.
  class InputRequired < Exception
    def initialize
      super("client input required")
    end
  end

  # Collects the client inputs a handler needs: elicitations, sampling and
  # roots. See `Context#request_inputs`.
  class InputBatch
    # Key => `{"method" => ..., "params" => ...}`.
    getter requests = {} of String => JSON::Any

    def initialize(@capabilities : JSON::Any, @era : Protocol::Era, @version : String)
    end

    # Asks the user to fill in a form described by *schema* (a flat object of
    # primitives).
    def elicit(key : Symbol | String, message : String, schema : Schema | JSON::Any) : self
      requested = schema.is_a?(Schema) ? schema.to_any : schema
      Schema.check_elicitation!(requested)
      require_capability!("elicitation", JSON.parse(%({"elicitation":{}}))) do |caps|
        e = caps["elicitation"]?.try(&.as_h?)
        # An empty object means form mode; `form` explicitly too.
        !e.nil? && (e.empty? || e.has_key?("form") || !e.has_key?("url"))
      end
      params = {"message" => JSON::Any.new(message), "requestedSchema" => requested}
      params["mode"] = JSON::Any.new("form") if url_mode_known?
      add(key, "elicitation/create", params)
    end

    # Builds the form schema with the `Schema` DSL.
    def elicit(key : Symbol | String, message : String, &) : self
      schema = Schema.new
      with schema yield schema
      elicit(key, message, schema)
    end

    # Asks the user to visit *url* (out-of-band interaction such as OAuth or
    # payments). The response only tells whether the user agreed.
    def elicit_url(key : Symbol | String, message : String, url : String) : self
      require_capability!("elicitation", JSON.parse(%({"elicitation":{"url":{}}}))) do |caps|
        !caps["elicitation"]?.try(&.as_h?).try(&.["url"]?).nil?
      end
      params = {"mode" => JSON::Any.new("url"), "message" => JSON::Any.new(message), "url" => JSON::Any.new(url)}
      # 2025-11-25 requires an elicitationId for URL mode.
      params["elicitationId"] = JSON::Any.new(Random::Secure.hex(16)) if @era.legacy?
      add(key, "elicitation/create", params)
    end

    # Asks the client's LLM for a completion of a single user *prompt*.
    def sample(key : Symbol | String, prompt : String, *, max_tokens : Int32, system_prompt : String? = nil,
               temperature : Float64? = nil, stop_sequences : Array(String)? = nil,
               model_preferences : JSON::Any? = nil, tools : Array(Protocol::Tool)? = nil,
               tool_choice : String? = nil) : self
      message = JSON::Any.new({
        "role"    => JSON::Any.new("user"),
        "content" => JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(prompt)}),
      })
      sample(key, [message], max_tokens: max_tokens, system_prompt: system_prompt, temperature: temperature,
        stop_sequences: stop_sequences, model_preferences: model_preferences, tools: tools, tool_choice: tool_choice)
    end

    # Asks the client's LLM for a completion of *messages*
    # (`SamplingMessage` objects).
    #
    # With *tools* the LLM may answer with `tool_use` blocks (see
    # `SamplingResult#tool_uses`); run them and continue the conversation
    # with a user message of `tool_result` blocks. This needs the client
    # capability `sampling.tools`. *tool_choice* is `"auto"`, `"required"`
    # or `"none"`.
    def sample(key : Symbol | String, messages : Array(JSON::Any), *, max_tokens : Int32,
               system_prompt : String? = nil, temperature : Float64? = nil,
               stop_sequences : Array(String)? = nil, model_preferences : JSON::Any? = nil,
               include_context : String? = nil, metadata : JSON::Any? = nil,
               tools : Array(Protocol::Tool)? = nil, tool_choice : String? = nil) : self
      require_capability!("sampling", JSON.parse(%({"sampling":{}}))) do |caps|
        !caps["sampling"]?.nil?
      end
      uses_tools = !tools.nil? || messages.any? { |m| InputBatch.blocks(m).any? { |b| {"tool_use", "tool_result"}.includes?(b["type"]?.try(&.as_s?)) } }
      if uses_tools
        require_capability!("sampling.tools", JSON.parse(%({"sampling":{"tools":{}}}))) do |caps|
          !caps["sampling"]?.try(&.as_h?).try(&.["tools"]?).nil?
        end
      end
      if tool_choice && !{"auto", "required", "none"}.includes?(tool_choice)
        raise ArgumentError.new("tool_choice must be auto, required or none")
      end
      InputBatch.check_tool_messages!(messages)
      params = {"messages" => JSON::Any.new(messages), "maxTokens" => JSON::Any.new(max_tokens.to_i64)}
      params["systemPrompt"] = JSON::Any.new(system_prompt) if system_prompt
      params["temperature"] = JSON::Any.new(temperature) if temperature
      params["stopSequences"] = JSON::Any.new(stop_sequences.map { |s| JSON::Any.new(s) }) if stop_sequences
      params["modelPreferences"] = model_preferences if model_preferences
      params["includeContext"] = JSON::Any.new(include_context) if include_context
      params["metadata"] = metadata if metadata
      params["tools"] = JSON.parse(tools.to_json) if tools
      params["toolChoice"] = JSON::Any.new({"mode" => JSON::Any.new(tool_choice)}) if tool_choice
      add(key, "sampling/createMessage", params)
    end

    # The content blocks of a sampling message (single block or array).
    def self.blocks(message : JSON::Any) : Array(JSON::Any)
      content = message["content"]? || return [] of JSON::Any
      content.as_a? || [content]
    end

    # Enforces the sampling tool rules: a user message with `tool_result`
    # blocks contains nothing else, and every `tool_use` of an assistant
    # message is answered by a `tool_result` in the following user message.
    def self.check_tool_messages!(messages : Array(JSON::Any)) : Nil
      messages.each_with_index do |message, i|
        blocks = InputBatch.blocks(message)
        types = blocks.map(&.["type"]?.try(&.as_s?))
        if types.includes?("tool_result") && types.any? { |t| t != "tool_result" }
          raise ArgumentError.new("message #{i}: tool_result blocks must not be mixed with other content")
        end
        uses = blocks.select { |b| b["type"]?.try(&.as_s?) == "tool_use" }.compact_map(&.["id"]?.try(&.as_s?))
        next if uses.empty?
        following = messages[i + 1]?
        next if following.nil? # the conversation may end with the request to run tools
        answered = InputBatch.blocks(following).select { |b| b["type"]?.try(&.as_s?) == "tool_result" }
          .compact_map(&.["toolUseId"]?.try(&.as_s?))
        missing = uses - answered
        unless missing.empty?
          raise ArgumentError.new("message #{i + 1} must answer tool_use #{missing.join(", ")} with tool_result")
        end
      end
    end

    # Asks the client for its filesystem roots.
    def roots(key : Symbol | String) : self
      require_capability!("roots", JSON.parse(%({"roots":{}}))) do |caps|
        !caps["roots"]?.nil?
      end
      add(key, "roots/list", {} of String => JSON::Any)
    end

    # Whether *response* is an acceptable answer to the request at *key*.
    def valid_response?(key : String, response : JSON::Any) : Bool
      request = requests[key]? || return false
      resp = response.as_h? || return false
      case request["method"].as_s
      when "elicitation/create"
        result = Protocol::ElicitResult.from_json(response.to_json)
        if result.accepted? && (schema = request["params"]["requestedSchema"]?)
          return Schema.valid?(schema, JSON::Any.new(result.content || {} of String => JSON::Any))
        end
        true
      when "sampling/createMessage"
        return false unless resp["role"]?.try(&.as_s?) && resp.has_key?("content") && resp["model"]?.try(&.as_s?)
        InputBatch.blocks(response).all? { |b| !b.as_h?.nil? }
      when "roots/list"
        roots = resp["roots"]?.try(&.as_a?) || return false
        roots.all? { |r| !r.as_h?.try(&.["uri"]?).try(&.as_s?).nil? }
      else
        true
      end
    rescue JSON::Error | TypeCastError
      false
    end

    private def url_mode_known? : Bool
      @era.modern? || Protocol.at_least?(@version, "2025-11-25")
    end

    private def add(key : Symbol | String, method : String, params : Hash(String, JSON::Any)) : self
      k = key.to_s
      raise ArgumentError.new("duplicate input key #{k.inspect}") if requests.has_key?(k)
      requests[k] = JSON::Any.new({"method" => JSON::Any.new(method), "params" => JSON::Any.new(params)})
      self
    end

    private def require_capability!(name : String, required : JSON::Any, & : Hash(String, JSON::Any) -> Bool) : Nil
      caps = @capabilities.as_h? || {} of String => JSON::Any
      return if yield caps
      if @era.modern?
        data = JSON::Any.new({"requiredCapabilities" => required})
        raise MCP::Error.new(ErrorCode::MISSING_REQUIRED_CLIENT_CAPABILITY,
          "Missing required client capability: #{name}", data, 400)
      else
        raise MCP::Error.invalid_params("Client does not support #{name}")
      end
    end
  end

  # The answers to an `InputBatch`.
  struct InputAnswers
    getter raw : Hash(String, JSON::Any)

    def initialize(@raw : Hash(String, JSON::Any))
    end

    def [](key : Symbol | String) : JSON::Any
      @raw[key.to_s]
    end

    def []?(key : Symbol | String) : JSON::Any?
      @raw[key.to_s]?
    end

    # The answer to an elicitation.
    def elicit(key : Symbol | String) : Protocol::ElicitResult
      Protocol::ElicitResult.from_json(self[key].to_json)
    end

    # The answer to a sampling request (`CreateMessageResult`).
    def sample(key : Symbol | String) : SamplingResult
      SamplingResult.new(self[key])
    end

    # The client's roots.
    def roots(key : Symbol | String) : Array(Protocol::Root)
      Array(Protocol::Root).from_json(self[key]["roots"].to_json)
    end
  end

  # A sampling result (`CreateMessageResult`).
  struct SamplingResult
    getter raw : JSON::Any

    def initialize(@raw : JSON::Any)
    end

    def model : String
      raw["model"].as_s
    end

    def role : String
      raw["role"].as_s
    end

    def stop_reason : String?
      raw["stopReason"]?.try &.as_s?
    end

    # The `tool_use` blocks the LLM asked to run (`id`, `name`, `input`).
    def tool_uses : Array(JSON::Any)
      content = raw["content"]
      blocks = content.as_a? || [content]
      blocks.select { |b| b["type"]?.try(&.as_s?) == "tool_use" }
    end

    # The concatenated text of all text content blocks.
    def text : String
      content = raw["content"]
      blocks = content.as_a? || [content]
      blocks.compact_map { |b| b["type"]?.try(&.as_s?) == "text" ? b["text"]?.try(&.as_s?) : nil }.join
    end
  end
end
