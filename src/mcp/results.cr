module MCP
  # The result of a tool call.
  #
  # Tool handlers may return a `ToolResult`, or one of the values accepted by
  # `ToolResult.from`: a `String` (text), a content block, an array of content
  # blocks, `nil` (empty result) or any other JSON-serializable value, which
  # becomes `structuredContent` plus a text mirror.
  struct ToolResult
    getter content : Array(Protocol::Content)
    getter structured : JSON::Any?
    getter? error : Bool

    def initialize(@content : Array(Protocol::Content) = [] of Protocol::Content,
                   @structured : JSON::Any? = nil, @error : Bool = false)
    end

    # A text result.
    def self.text(text : String) : ToolResult
      new([Protocol::TextContent.new(text)] of Protocol::Content)
    end

    # A tool execution error the model can see and react to.
    def self.error(message : String) : ToolResult
      new([Protocol::TextContent.new(message)] of Protocol::Content, nil, true)
    end

    # A structured result. The serialized JSON is mirrored as a text block
    # for clients that do not read `structuredContent`.
    def self.structured(value, text : String? = nil) : ToolResult
      any = value.is_a?(JSON::Any) ? value : JSON.parse(value.to_json)
      new([Protocol::TextContent.new(text || any.to_json)] of Protocol::Content, any)
    end

    # Normalizes a handler return value.
    def self.from(value) : ToolResult
      case value
      when ToolResult               then value
      when String                   then text(value)
      when Nil                      then new
      when Protocol::Content        then new([value.as(Protocol::Content)])
      when Array(Protocol::Content) then new(value)
      else                               structured(value)
      end
    end

    def to_h : Hash(String, JSON::Any)
      h = {"content" => JSON.parse(content.to_json)}
      if s = structured
        h["structuredContent"] = s
      end
      h["isError"] = JSON::Any.new(true) if error?
      h
    end
  end

  # The result of reading a resource.
  struct ResourceResult
    getter contents : Array(Protocol::ResourceContents)
    # Overrides the server cache policy for this read (modern era).
    getter ttl : Time::Span?
    getter cache_scope : String?

    def initialize(@contents : Array(Protocol::ResourceContents), @ttl : Time::Span? = nil, @cache_scope : String? = nil)
    end

    # Normalizes a handler return value (other values are serialized as
    # JSON).
    def self.from(value, uri : String, mime_type : String?) : ResourceResult
      case value
      when ResourceResult                    then value
      when String                            then new([Protocol::ResourceContents.text(uri, value, mime_type)])
      when Bytes                             then new([Protocol::ResourceContents.blob(uri, value, mime_type)])
      when Protocol::ResourceContents        then new([value])
      when Array(Protocol::ResourceContents) then new(value)
      else                                        new([Protocol::ResourceContents.text(uri, value.to_json, mime_type || "application/json")])
      end
    end
  end

  # The result of getting a prompt.
  struct PromptResult
    getter messages : Array(Protocol::PromptMessage)
    getter description : String?

    def initialize(@messages : Array(Protocol::PromptMessage), @description : String? = nil)
    end

    def self.from(value) : PromptResult
      case value
      when PromptResult                   then value
      when String                         then new([Protocol::PromptMessage.user(value)])
      when Protocol::PromptMessage        then new([value])
      when Array(Protocol::PromptMessage) then new(value)
      else                                     raise ArgumentError.new("cannot convert #{value.class} to a prompt result")
      end
    end
  end

  # The result of a completion request.
  struct CompletionResult
    MAX_VALUES = 100

    getter values : Array(String)
    getter total : Int32?
    getter? has_more : Bool

    def initialize(values : Array(String), total : Int32? = nil, has_more : Bool? = nil)
      if values.size > MAX_VALUES
        @total = total || values.size
        @values = values.first(MAX_VALUES)
        @has_more = true
      else
        @values = values
        @total = total
        @has_more = has_more || false
      end
    end

    def self.from(value) : CompletionResult
      case value
      when CompletionResult then value
      when Array(String)    then new(value)
      when Nil              then new([] of String)
      else                       raise ArgumentError.new("cannot convert #{value.class} to a completion result")
      end
    end

    def to_h : Hash(String, JSON::Any)
      c = {"values" => JSON::Any.new(values.map { |v| JSON::Any.new(v) })}
      if t = total
        c["total"] = JSON::Any.new(t.to_i64)
      end
      c["hasMore"] = JSON::Any.new(true) if has_more?
      {"completion" => JSON::Any.new(c)}
    end
  end

  # Shorthand for `MCP::Protocol::TextContent.new`.
  def self.text(text : String) : Protocol::TextContent
    Protocol::TextContent.new(text)
  end

  # Shorthand for `MCP::ToolResult.error`.
  def self.error_result(message : String) : ToolResult
    ToolResult.error(message)
  end

  # Shorthand for `MCP::ToolResult.structured`.
  def self.structured(value, text : String? = nil) : ToolResult
    ToolResult.structured(value, text)
  end

  # A user prompt message.
  def self.user_text(text : String) : Protocol::PromptMessage
    Protocol::PromptMessage.user(text)
  end

  # An assistant prompt message.
  def self.assistant_text(text : String) : Protocol::PromptMessage
    Protocol::PromptMessage.assistant(text)
  end
end
