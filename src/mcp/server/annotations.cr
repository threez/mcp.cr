module MCP
  # Marks a method as a tool. The `inputSchema` is derived from the typed
  # arguments; an argument typed `MCP::Context` receives the context.
  #
  # Options: `name`, `title`, `description`, `read_only`, `destructive`,
  # `idempotent`, `open_world`, `params` (argument descriptions, e.g.
  # `{vm: "VM name"}`) and `headers` (`x-mcp-header` names, e.g.
  # `{vm: "Vm"}`).
  annotation Tool
  end

  # Marks a method as a resource (`uri`, `name`, `title`, `description`,
  # `mime_type`). If `uri` is a template (`hv://vm/{name}`), the method
  # receives the variables as `String` arguments.
  annotation Resource
  end

  # Marks a method as a prompt (`name`, `title`, `description`, `params`).
  # Arguments must be `String` (required) or `String?` (optional).
  annotation Prompt
  end

  # Include in a class to declare tools, resources and prompts with
  # annotations, then `server.register(instance)`.
  #
  # ```
  # class VMTools
  #   include MCP::Annotated
  #
  #   @[MCP::Tool(description: "Stop a VM", destructive: true, params: {vm: "VM name"})]
  #   def vm_stop(vm : String, force : Bool = false) : String
  #     "stopped #{vm}"
  #   end
  #
  #   @[MCP::Resource(uri: "hv://vm/{name}", name: "VM", mime_type: "application/json")]
  #   def vm(name : String, ctx : MCP::Context)
  #     {name: name}
  #   end
  # end
  #
  # server.register(VMTools.new)
  # ```
  module Annotated
    # :nodoc:
    #
    # The JSON Schema of a Crystal type: `String`, `Bool`, integers,
    # floats, enums (as string enums), `Array(T)`, `Hash(String, T)`;
    # anything else is unconstrained. `Nil` is stripped (optionality is
    # expressed through `required`).
    def self.schema_for(type : T.class) : JSON::Any forall T
      {% begin %}
        {% types = T.union_types.reject { |t| t == Nil } %}
        {% if types.size != 1 %}
          JSON::Any.new({} of String => JSON::Any)
        {% else %}
          {% t = types[0] %}
          {% if t <= String %}
            JSON::Any.new({"type" => JSON::Any.new("string")})
          {% elsif t <= Bool %}
            JSON::Any.new({"type" => JSON::Any.new("boolean")})
          {% elsif t <= Int %}
            JSON::Any.new({"type" => JSON::Any.new("integer")})
          {% elsif t <= Float %}
            JSON::Any.new({"type" => JSON::Any.new("number")})
          {% elsif t <= Enum %}
            JSON::Any.new({
              "type" => JSON::Any.new("string"),
              "enum" => JSON::Any.new([{% for c in t.constants %}JSON::Any.new({{ c.stringify.underscore }}),{% end %}] of JSON::Any),
            })
          {% elsif t <= Array %}
            JSON::Any.new({"type" => JSON::Any.new("array"), "items" => schema_for({{ t.type_vars[0] }})})
          {% elsif t <= Hash %}
            JSON::Any.new({"type" => JSON::Any.new("object"), "additionalProperties" => schema_for({{ t.type_vars[1] }})})
          {% else %}
            JSON::Any.new({} of String => JSON::Any)
          {% end %}
        {% end %}
      {% end %}
    end

    # :nodoc:
    def self.object_schema(properties : Hash(String, JSON::Any), required : Array(String)) : JSON::Any
      h = {"type" => JSON::Any.new("object")}
      if properties.empty?
        h["additionalProperties"] = JSON::Any.new(false)
      else
        h["properties"] = JSON::Any.new(properties)
        h["required"] = JSON::Any.new(required.map { |r| JSON::Any.new(r) }) unless required.empty?
      end
      JSON::Any.new(h)
    end

    macro included
      macro finished
        __define_register
      end
    end

    # Registers every annotated method with the server.
    abstract def mcp_register(server : ::MCP::Server) : Nil

    # :nodoc:
    macro __define_register
      # Registers every annotated method with *server*.
      def mcp_register(server : ::MCP::Server) : Nil
      {% for m in @type.methods %}
        {% if ann = m.annotation(::MCP::Tool) %}
          begin
            %props = {} of String => JSON::Any
            %required = [] of String
            {% descs = ann[:params] || {} of Nil => Nil %}
            {% headers = ann[:headers] || {} of Nil => Nil %}
            {% for arg in m.args %}
              {% if arg.restriction.is_a?(Nop) %}
                {% raise "MCP::Tool #{@type}##{m.name}: argument #{arg.name} needs a type restriction" %}
              {% end %}
              {% rt = arg.restriction.resolve %}
              {% unless rt.union_types.any? { |t| t <= ::MCP::Context } %}
                %prop = ::MCP::Annotated.schema_for({{ rt }}).as_h.dup
                {% if d = (descs[arg.name.symbolize] || descs[arg.name.stringify]) %}
                  %prop["description"] = JSON::Any.new({{ d }})
                {% end %}
                {% if h = (headers[arg.name.symbolize] || headers[arg.name.stringify]) %}
                  %prop["x-mcp-header"] = JSON::Any.new({{ h }})
                {% end %}
                {% if !arg.default_value.is_a?(Nop) %}
                  %default = {{ arg.default_value }}
                  %prop["default"] = JSON.parse(%default.to_json) unless %default.nil?
                {% elsif !rt.nilable? %}
                  %required << {{ arg.name.stringify }}
                {% end %}
                %props[{{ arg.name.stringify }}] = JSON::Any.new(%prop)
              {% end %}
            {% end %}

            %annotations = ::MCP::Protocol::ToolAnnotations.new(
              {{ ann[:title] }}, {{ ann[:read_only] }}, {{ ann[:destructive] }}, {{ ann[:idempotent] }}, {{ ann[:open_world] }})
            %tool = ::MCP::Protocol::Tool.new(
              {{ ann[:name] || m.name.stringify }},
              ::MCP::Annotated.object_schema(%props, %required),
              title: {{ ann[:title] }},
              description: {{ ann[:description] }},
              annotations: %annotations.empty? ? nil : %annotations)
            server.add_tool(%tool) do |%args, %ctx|
              ::MCP::ToolResult.from(
                {{ m.name }}(
                  {% for arg in m.args %}
                    {% rt = arg.restriction.resolve %}
                    {% if rt.union_types.any? { |t| t <= ::MCP::Context } %}
                      {{ arg.name }}: %ctx,
                    {% elsif !arg.default_value.is_a?(Nop) %}
                      {{ arg.name }}: (%v = %args[{{ arg.name.stringify }}]?) ? ({{ rt }}).from_json(%v.to_json) : {{ arg.default_value }},
                    {% elsif rt.nilable? %}
                      {{ arg.name }}: %args[{{ arg.name.stringify }}]?.try { |__mcp_value| ({{ rt }}).from_json(__mcp_value.to_json) },
                    {% else %}
                      {{ arg.name }}: ({{ rt }}).from_json(%args[{{ arg.name.stringify }}].to_json),
                    {% end %}
                  {% end %}
                )
              )
            end
          end
        {% end %}

        {% if ann = m.annotation(::MCP::Resource) %}
          {% uri = ann[:uri] || raise "MCP::Resource #{@type}##{m.name} needs a uri" %}
          {% if uri.includes?("{") %}
            %template = ::MCP::Protocol::ResourceTemplate.new({{ uri }}, {{ ann[:name] || m.name.stringify }},
              title: {{ ann[:title] }}, description: {{ ann[:description] }}, mime_type: {{ ann[:mime_type] }})
            server.add_resource_template(%template) do |%vars, %ctx|
              ::MCP::ResourceResult.from(
                {{ m.name }}(
                  {% for arg in m.args %}
                    {% rt = arg.restriction.resolve %}
                    {% if rt.union_types.any? { |t| t <= ::MCP::Context } %}
                      {{ arg.name }}: %ctx,
                    {% else %}
                      {{ arg.name }}: %vars[{{ arg.name.stringify }}]{% if rt.nilable? %}?{% end %},
                    {% end %}
                  {% end %}
                ),
                %ctx.params["uri"].as_s, {{ ann[:mime_type] }})
            end
          {% else %}
            %resource = ::MCP::Protocol::Resource.new({{ uri }}, {{ ann[:name] || m.name.stringify }},
              title: {{ ann[:title] }}, description: {{ ann[:description] }}, mime_type: {{ ann[:mime_type] }})
            server.add_resource(%resource) do |%ctx|
              ::MCP::ResourceResult.from(
                {{ m.name }}(
                  {% for arg in m.args %}
                    {{ arg.name }}: %ctx,
                  {% end %}
                ),
                {{ uri }}, {{ ann[:mime_type] }})
            end
          {% end %}
        {% end %}

        {% if ann = m.annotation(::MCP::Prompt) %}
          {% descs = ann[:params] || {} of Nil => Nil %}
          %arguments = [] of ::MCP::Protocol::PromptArgument
          {% for arg in m.args %}
            {% rt = arg.restriction.resolve %}
            {% unless rt.union_types.any? { |t| t <= ::MCP::Context } %}
              %arguments << ::MCP::Protocol::PromptArgument.new({{ arg.name.stringify }},
                description: {{ descs[arg.name.symbolize] || descs[arg.name.stringify] }},
                required: {{ rt.nilable? || !arg.default_value.is_a?(Nop) ? nil : true }})
            {% end %}
          {% end %}
          %prompt = ::MCP::Protocol::Prompt.new({{ ann[:name] || m.name.stringify }}, title: {{ ann[:title] }},
            description: {{ ann[:description] }}, arguments: %arguments.empty? ? nil : %arguments)
          server.add_prompt(%prompt) do |%pargs, %ctx|
            ::MCP::PromptResult.from(
              {{ m.name }}(
                {% for arg in m.args %}
                  {% rt = arg.restriction.resolve %}
                  {% if rt.union_types.any? { |t| t <= ::MCP::Context } %}
                    {{ arg.name }}: %ctx,
                  {% elsif !arg.default_value.is_a?(Nop) %}
                    {{ arg.name }}: %pargs[{{ arg.name.stringify }}]? || {{ arg.default_value }},
                  {% elsif rt.nilable? %}
                    {{ arg.name }}: %pargs[{{ arg.name.stringify }}]?,
                  {% else %}
                    {{ arg.name }}: %pargs[{{ arg.name.stringify }}],
                  {% end %}
                {% end %}
              )
            )
          end
        {% end %}
      {% end %}
      end
    end
  end
end
