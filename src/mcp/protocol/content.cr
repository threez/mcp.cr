module MCP
  module Protocol
    # A content block in tool results and prompt messages. The concrete type
    # is selected by the `type` field.
    abstract struct Content
      include JSON::Serializable

      use_json_discriminator "type", {
        "text"          => TextContent,
        "image"         => ImageContent,
        "audio"         => AudioContent,
        "resource_link" => ResourceLink,
        "resource"      => EmbeddedResource,
      }
    end

    # Plain text.
    struct TextContent < Content
      getter type : String = "text"
      getter text : String
      getter annotations : Annotations?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@text : String, @annotations : Annotations? = nil, @meta : JSON::Any? = nil)
      end
    end

    # A base64-encoded image.
    struct ImageContent < Content
      getter type : String = "image"
      getter data : String
      @[JSON::Field(key: "mimeType")]
      getter mime_type : String
      getter annotations : Annotations?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@data : String, @mime_type : String, @annotations : Annotations? = nil, @meta : JSON::Any? = nil)
      end

      def self.from_bytes(bytes : Bytes, mime_type : String) : ImageContent
        new(Base64.strict_encode(bytes), mime_type)
      end
    end

    # Base64-encoded audio.
    struct AudioContent < Content
      getter type : String = "audio"
      getter data : String
      @[JSON::Field(key: "mimeType")]
      getter mime_type : String
      getter annotations : Annotations?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@data : String, @mime_type : String, @annotations : Annotations? = nil, @meta : JSON::Any? = nil)
      end

      def self.from_bytes(bytes : Bytes, mime_type : String) : AudioContent
        new(Base64.strict_encode(bytes), mime_type)
      end
    end

    # A link to a resource the client may read.
    struct ResourceLink < Content
      getter type : String = "resource_link"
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

    # A resource embedded inline.
    struct EmbeddedResource < Content
      getter type : String = "resource"
      getter resource : ResourceContents
      getter annotations : Annotations?
      @[JSON::Field(key: "_meta")]
      getter meta : JSON::Any?

      def initialize(@resource : ResourceContents, @annotations : Annotations? = nil, @meta : JSON::Any? = nil)
      end
    end

    # A message of a prompt.
    struct PromptMessage
      include JSON::Serializable

      # `"user"` or `"assistant"`.
      getter role : String
      getter content : Content

      def initialize(@role : String, @content : Content)
      end

      def self.user(text : String) : PromptMessage
        new("user", TextContent.new(text))
      end

      def self.assistant(text : String) : PromptMessage
        new("assistant", TextContent.new(text))
      end
    end
  end
end
