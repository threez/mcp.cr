module MCP
  class Server
    # Builds a server with the DSL.
    #
    # ```
    # server = MCP::Server.build(name: "fbsd-hv", version: "0.1.0") do
    #   instructions "Manage throwaway FreeBSD VMs"
    #   cache ttl: 30.seconds, scope: :private
    #
    #   tool "vm_exec" do
    #     description "Runs a command in a VM and returns its output"
    #     annotations destructive: true, open_world: false
    #     input do
    #       string :vm, required: true, header: "Vm"
    #       string :command, required: true
    #     end
    #     call do |args, ctx|
    #       run(args.string("vm"), args.string("command"))
    #     end
    #   end
    #
    #   resource "hv://status", name: "Host status", mime_type: "application/json" do |ctx|
    #     status.to_json
    #   end
    #
    #   resource_template "hv://vm/{name}", name: "VM" do |vars, ctx|
    #     vm(vars["name"]).to_json
    #   end
    #
    #   prompt "debug_vm" do
    #     argument :vm, required: true
    #     get { |args, ctx| "Investigate why #{args["vm"]} is failing" }
    #   end
    #
    #   complete prompt: "debug_vm", argument: "vm" do |value, _context, _ctx|
    #     vm_names.select(&.starts_with?(value))
    #   end
    # end
    # ```
    def self.build(name : String, version : String, *, title : String? = nil, description : String? = nil,
                   website_url : String? = nil, icons : Array(Protocol::Icon)? = nil,
                   secret : Bytes | String? = nil, &) : Server
      server = new(name, version, title: title, description: description, website_url: website_url,
        icons: icons, secret: secret)
      builder = Builder.new(server)
      with builder yield builder
      server
    end

    # Registers the tools, resources and prompts of an object that includes
    # `MCP::Annotated`.
    def register(object : MCP::Annotated) : self
      object.mcp_register(self)
      self
    end

    # Receiver of the top-level DSL.
    class Builder
      getter server : Server

      def initialize(@server : Server)
      end

      def instructions(text : String) : Nil
        @server.instructions = text
      end

      # Cache policy for discover, list and read results (modern era).
      def cache(ttl : Time::Span, scope : Symbol | String = :private) : Nil
        s = scope.to_s
        raise ArgumentError.new("cache scope must be public or private") unless {"public", "private"}.includes?(s)
        @server.cache_ttl = ttl
        @server.cache_scope = s
      end

      def page_size(size : Int32) : Nil
        raise ArgumentError.new("page size must be positive") unless size > 0
        @server.page_size = size
      end

      def logging(enabled : Bool) : Nil
        @server.logging = enabled
      end

      # Restricts the accepted protocol revisions.
      def protocol_versions(*versions : String) : Nil
        versions.each do |v|
          raise ArgumentError.new("unsupported protocol version #{v}") unless Protocol.supported?(v)
        end
        @server.protocol_versions = versions.to_a
      end

      # Advertises a capability even while nothing is registered for it.
      def capability(name : Symbol | String) : Nil
        @server.declare(name)
      end

      # Defines a tool.
      def tool(name : String, &) : ToolDef
        builder = ToolBuilder.new(name)
        with builder yield builder
        @server.add_tool(builder.build)
      end

      # Defines a concrete resource.
      def resource(uri : String, name : String, *, title : String? = nil, description : String? = nil,
                   mime_type : String? = nil, size : Int64? = nil, annotations : Protocol::Annotations? = nil,
                   icons : Array(Protocol::Icon)? = nil, &handler : Context -> ResourceReturn) : ResourceDef
        resource = Protocol::Resource.new(uri, name, title, description, mime_type, annotations, size, icons)
        @server.add_resource(resource, &handler)
      end

      # Defines a resource template; the block receives the URI variables.
      def resource_template(uri_template : String, name : String, *, title : String? = nil,
                            description : String? = nil, mime_type : String? = nil,
                            annotations : Protocol::Annotations? = nil, icons : Array(Protocol::Icon)? = nil,
                            allow_unsafe : Bool = false,
                            &handler : Hash(String, String), Context -> ResourceReturn) : TemplateDef
        template = Protocol::ResourceTemplate.new(uri_template, name, title, description, mime_type, annotations, icons)
        @server.add_resource_template(template, allow_unsafe, &handler)
      end

      # Defines a prompt.
      def prompt(name : String, &) : PromptDef
        builder = PromptBuilder.new(name)
        with builder yield builder
        prompt, handler = builder.build
        @server.add_prompt(prompt, &handler)
      end

      # Defines completion for a prompt argument or a resource template
      # variable. The block receives the partial value, the other arguments
      # already filled in, and the context.
      def complete(*, argument : String | Symbol, prompt : String? = nil, resource : String? = nil,
                   &handler : String, Hash(String, String), Context -> CompletionReturn) : Nil
        if prompt && !resource
          @server.add_completion("ref/prompt", prompt, argument.to_s, &handler)
        elsif resource && !prompt
          @server.add_completion("ref/resource", resource, argument.to_s, &handler)
        else
          raise ArgumentError.new("complete needs exactly one of prompt: or resource:")
        end
      end

      # Registers an `MCP::Annotated` object.
      def register(object : MCP::Annotated) : Nil
        @server.register(object)
      end
    end

    # Receiver of the `tool` DSL.
    class ToolBuilder
      getter name : String
      @title : String? = nil
      @description : String? = nil
      @icons : Array(Protocol::Icon)? = nil
      @annotations : Protocol::ToolAnnotations? = nil
      @input : JSON::Any = Schema.new.to_any
      @output : JSON::Any? = nil
      @meta : JSON::Any? = nil
      @handler : ToolHandler? = nil

      def initialize(@name : String)
      end

      def title(text : String) : Nil
        @title = text
      end

      def description(text : String) : Nil
        @description = text
      end

      def icon(src : String, *, mime_type : String? = nil, sizes : Array(String)? = nil, theme : String? = nil) : Nil
        (@icons ||= [] of Protocol::Icon) << Protocol::Icon.new(src, mime_type, sizes, theme)
      end

      # Behavioural hints (`readOnlyHint`, `destructiveHint`,
      # `idempotentHint`, `openWorldHint`).
      def annotations(*, read_only : Bool? = nil, destructive : Bool? = nil, idempotent : Bool? = nil,
                      open_world : Bool? = nil, title : String? = nil) : Nil
        @annotations = Protocol::ToolAnnotations.new(title, read_only, destructive, idempotent, open_world)
      end

      # Describes the arguments with the `Schema` DSL.
      def input(&) : Nil
        schema = Schema.new
        with schema yield schema
        @input = schema.to_any
      end

      # Uses a raw JSON Schema for the arguments.
      def input(schema : Schema | JSON::Any) : Nil
        @input = schema.is_a?(Schema) ? schema.to_any : schema
      end

      # Describes the structured result with the `Schema` DSL. Results are
      # then checked against it.
      def output(&) : Nil
        schema = Schema.new
        with schema yield schema
        @output = schema.to_any
      end

      def output(schema : Schema | JSON::Any) : Nil
        @output = schema.is_a?(Schema) ? schema.to_any : schema
      end

      def meta(value : JSON::Any) : Nil
        @meta = value
      end

      # The handler. It receives the validated arguments and the context and
      # returns a `ToolResult`, `String`, content block(s), `JSON::Any` or
      # `nil`. Raised exceptions become `isError` results.
      def call(&handler : Arguments, Context -> ToolReturn) : Nil
        @handler = handler
      end

      def build : ToolDef
        handler = @handler || raise ArgumentError.new("tool #{@name.inspect} has no call handler")
        annotations = @annotations.try { |a| a.empty? ? nil : a }
        tool = Protocol::Tool.new(@name, @input, @title, @description, @output, annotations, @icons, @meta)
        ToolDef.new(tool, handler)
      end
    end

    # Receiver of the `prompt` DSL.
    class PromptBuilder
      @title : String? = nil
      @description : String? = nil
      @icons : Array(Protocol::Icon)? = nil
      @arguments = [] of Protocol::PromptArgument
      @handler : PromptHandler? = nil

      def initialize(@name : String)
      end

      def title(text : String) : Nil
        @title = text
      end

      def description(text : String) : Nil
        @description = text
      end

      def icon(src : String, *, mime_type : String? = nil, sizes : Array(String)? = nil, theme : String? = nil) : Nil
        (@icons ||= [] of Protocol::Icon) << Protocol::Icon.new(src, mime_type, sizes, theme)
      end

      def argument(name : Symbol | String, *, required : Bool = false, description : String? = nil,
                   title : String? = nil) : Nil
        @arguments << Protocol::PromptArgument.new(name.to_s, title, description, required ? true : nil)
      end

      # The handler: receives the (string) arguments and the context.
      def get(&handler : Hash(String, String), Context -> PromptReturn) : Nil
        @handler = handler
      end

      def build : {Protocol::Prompt, PromptHandler}
        handler = @handler || raise ArgumentError.new("prompt #{@name.inspect} has no get handler")
        args = @arguments.empty? ? nil : @arguments
        {Protocol::Prompt.new(@name, @title, @description, args, @icons), handler}
      end
    end
  end
end
