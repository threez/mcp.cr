module MCP
  module Protocol
    # An icon for an implementation, tool, prompt or resource.
    struct Icon
      include JSON::Serializable

      getter src : String
      @[JSON::Field(key: "mimeType")]
      getter mime_type : String?
      getter sizes : Array(String)?
      # `"light"` or `"dark"`.
      getter theme : String?

      def initialize(@src : String, @mime_type : String? = nil, @sizes : Array(String)? = nil, @theme : String? = nil)
      end
    end

    # Name and version of a client or server.
    struct Implementation
      include JSON::Serializable

      getter name : String
      getter version : String
      getter title : String?
      getter description : String?
      @[JSON::Field(key: "websiteUrl")]
      getter website_url : String?
      getter icons : Array(Icon)?

      def initialize(@name : String, @version : String, @title : String? = nil,
                     @description : String? = nil, @website_url : String? = nil,
                     @icons : Array(Icon)? = nil)
      end
    end

    # Hints for clients about how to use or display an object.
    struct Annotations
      include JSON::Serializable

      # `"user"` and/or `"assistant"`.
      getter audience : Array(String)?
      # 0.0 (least important) to 1.0 (most important).
      getter priority : Float64?
      # ISO 8601 timestamp.
      @[JSON::Field(key: "lastModified")]
      getter last_modified : String?

      def initialize(@audience : Array(String)? = nil, @priority : Float64? = nil, @last_modified : String? = nil)
      end
    end

    # Behavioural hints for a tool. Clients must treat them as untrusted
    # unless the server is trusted.
    struct ToolAnnotations
      include JSON::Serializable

      getter title : String?
      @[JSON::Field(key: "readOnlyHint")]
      getter read_only : Bool?
      @[JSON::Field(key: "destructiveHint")]
      getter destructive : Bool?
      @[JSON::Field(key: "idempotentHint")]
      getter idempotent : Bool?
      @[JSON::Field(key: "openWorldHint")]
      getter open_world : Bool?

      def initialize(@title : String? = nil, @read_only : Bool? = nil, @destructive : Bool? = nil,
                     @idempotent : Bool? = nil, @open_world : Bool? = nil)
      end

      def empty? : Bool
        title.nil? && read_only.nil? && destructive.nil? && idempotent.nil? && open_world.nil?
      end
    end

    # A tool definition as listed by `tools/list`.
    struct Tool
      include JSON::Serializable

      getter name : String
      getter title : String?
      getter description : String?
      getter icons : Array(Icon)?
      @[JSON::Field(key: "inputSchema")]
      getter input_schema : JSON::Any
      @[JSON::Field(key: "outputSchema")]
      getter output_schema : JSON::Any?
      getter annotations : ToolAnnotations?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@name : String, @input_schema : JSON::Any, @title : String? = nil,
                     @description : String? = nil, @output_schema : JSON::Any? = nil,
                     @annotations : ToolAnnotations? = nil, @icons : Array(Icon)? = nil,
                     @meta : JSON::Any? = nil)
      end
    end

    # A concrete resource as listed by `resources/list`.
    struct Resource
      include JSON::Serializable

      getter uri : String
      getter name : String
      getter title : String?
      getter description : String?
      @[JSON::Field(key: "mimeType")]
      getter mime_type : String?
      getter annotations : Annotations?
      getter size : Int64?
      getter icons : Array(Icon)?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@uri : String, @name : String, @title : String? = nil, @description : String? = nil,
                     @mime_type : String? = nil, @annotations : Annotations? = nil, @size : Int64? = nil,
                     @icons : Array(Icon)? = nil, @meta : JSON::Any? = nil)
      end
    end

    # A parameterised resource (RFC 6570 URI template).
    struct ResourceTemplate
      include JSON::Serializable

      @[JSON::Field(key: "uriTemplate")]
      getter uri_template : String
      getter name : String
      getter title : String?
      getter description : String?
      @[JSON::Field(key: "mimeType")]
      getter mime_type : String?
      getter annotations : Annotations?
      getter icons : Array(Icon)?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@uri_template : String, @name : String, @title : String? = nil,
                     @description : String? = nil, @mime_type : String? = nil,
                     @annotations : Annotations? = nil, @icons : Array(Icon)? = nil,
                     @meta : JSON::Any? = nil)
      end
    end

    # The contents of a resource: either `text` or base64 `blob`.
    struct ResourceContents
      include JSON::Serializable

      getter uri : String
      @[JSON::Field(key: "mimeType")]
      getter mime_type : String?
      getter text : String?
      getter blob : String?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@uri : String, @text : String? = nil, @blob : String? = nil,
                     @mime_type : String? = nil, @meta : JSON::Any? = nil)
      end

      # Text contents.
      def self.text(uri : String, text : String, mime_type : String? = nil) : ResourceContents
        new(uri, text: text, mime_type: mime_type)
      end

      # Binary contents (base64-encoded on the wire).
      def self.blob(uri : String, data : Bytes | String, mime_type : String? = nil) : ResourceContents
        new(uri, blob: Base64.strict_encode(data), mime_type: mime_type)
      end

      # Decoded binary contents.
      def bytes : Bytes?
        blob.try { |b| Base64.decode(b) }
      end

      def after_initialize
        if text.nil? == blob.nil?
          raise JSON::SerializableError.new("resource contents need exactly one of text or blob", "ResourceContents", nil, 0, 0, nil)
        end
      end
    end

    # A declared prompt argument.
    struct PromptArgument
      include JSON::Serializable

      getter name : String
      getter title : String?
      getter description : String?
      getter required : Bool?

      def initialize(@name : String, @title : String? = nil, @description : String? = nil, @required : Bool? = nil)
      end
    end

    # A prompt as listed by `prompts/list`.
    struct Prompt
      include JSON::Serializable

      getter name : String
      getter title : String?
      getter description : String?
      getter arguments : Array(PromptArgument)?
      getter icons : Array(Icon)?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@name : String, @title : String? = nil, @description : String? = nil,
                     @arguments : Array(PromptArgument)? = nil, @icons : Array(Icon)? = nil,
                     @meta : JSON::Any? = nil)
      end
    end

    # A filesystem root exposed by the client.
    struct Root
      include JSON::Serializable

      getter uri : String
      getter name : String?

      def initialize(@uri : String, @name : String? = nil)
      end
    end

    # The answer to an elicitation.
    struct ElicitResult
      include JSON::Serializable

      # `"accept"`, `"decline"` or `"cancel"`.
      getter action : String
      getter content : Hash(String, JSON::Any)?

      def initialize(@action : String, @content : Hash(String, JSON::Any)? = nil)
      end

      def self.accept(content : Hash(String, JSON::Any) = {} of String => JSON::Any) : ElicitResult
        new("accept", content)
      end

      def self.decline : ElicitResult
        new("decline")
      end

      def self.cancel : ElicitResult
        new("cancel")
      end

      def accepted? : Bool
        action == "accept"
      end

      def declined? : Bool
        action == "decline"
      end

      def cancelled? : Bool
        action == "cancel"
      end

      # A submitted field (raises `KeyError` if absent).
      def [](key : String) : JSON::Any
        (content || raise KeyError.new("elicitation has no content"))[key]
      end

      def []?(key : String) : JSON::Any?
        content.try &.[key]?
      end

      def after_initialize
        unless {"accept", "decline", "cancel"}.includes?(action)
          raise JSON::SerializableError.new("invalid elicitation action #{action.inspect}", "ElicitResult", nil, 0, 0, nil)
        end
      end
    end
  end
end
