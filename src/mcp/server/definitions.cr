module MCP
  # Values a tool handler may return (see `ToolResult.from`).
  alias ToolReturn = ToolResult | String | Protocol::Content | Array(Protocol::Content) | JSON::Any?
  # Values a resource handler may return; `nil` means "not found".
  alias ResourceReturn = ResourceResult | String | Bytes | Protocol::ResourceContents | Array(Protocol::ResourceContents)?
  # Values a prompt handler may return (see `PromptResult.from`).
  alias PromptReturn = PromptResult | String | Protocol::PromptMessage | Array(Protocol::PromptMessage)
  # Values a completion handler may return.
  alias CompletionReturn = CompletionResult | Array(String)?

  class Server
    alias ToolHandler = Arguments, Context -> ToolReturn
    alias ResourceHandler = Context -> ResourceReturn
    alias TemplateHandler = Hash(String, String), Context -> ResourceReturn
    alias PromptHandler = Hash(String, String), Context -> PromptReturn
    alias CompletionHandler = String, Hash(String, String), Context -> CompletionReturn

    # A registered tool.
    class ToolDef
      getter tool : Protocol::Tool
      getter handler : ToolHandler
      getter header_params : Array(Schema::HeaderParam)

      # Raises `ArgumentError` for invalid names or `x-mcp-header`
      # annotations.
      def initialize(@tool : Protocol::Tool, @handler : ToolHandler)
        ToolDef.check_name!(@tool.name)
        unless @tool.input_schema.as_h?.try(&.["type"]?.try(&.as_s?)) == "object"
          raise ArgumentError.new("tool #{@tool.name.inspect}: inputSchema must be an object schema")
        end
        @header_params = self.class.header_params(@tool)
      end

      protected def self.header_params(tool : Protocol::Tool) : Array(Schema::HeaderParam)
        Schema.header_paths(tool.input_schema)
      rescue ex : ArgumentError
        raise ArgumentError.new("tool #{tool.name.inspect}: #{ex.message}")
      end

      # Tool names SHOULD be 1-128 characters of `A-Za-z0-9_-.`; this
      # library enforces it so names are always header- and model-safe.
      def self.check_name!(name : String) : Nil
        unless name.matches?(/\A[A-Za-z0-9_\-.]{1,128}\z/)
          raise ArgumentError.new("tool #{name.inspect}: name must be 1-128 characters of A-Za-z0-9_-.")
        end
      end
    end

    # A registered concrete resource.
    class ResourceDef
      getter resource : Protocol::Resource
      getter handler : ResourceHandler

      def initialize(@resource : Protocol::Resource, @handler : ResourceHandler)
      end
    end

    # A registered resource template.
    class TemplateDef
      getter template : Protocol::ResourceTemplate
      getter matcher : UriTemplate
      getter handler : TemplateHandler

      def initialize(@template : Protocol::ResourceTemplate, @handler : TemplateHandler, allow_unsafe : Bool = false)
        @matcher = UriTemplate.new(@template.uri_template, allow_unsafe)
      end
    end

    # A registered prompt.
    class PromptDef
      getter prompt : Protocol::Prompt
      getter handler : PromptHandler

      def initialize(@prompt : Protocol::Prompt, @handler : PromptHandler)
      end
    end
  end
end
