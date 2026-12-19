module MCP
  # Builder for the JSON Schemas used as tool `inputSchema` / `outputSchema`
  # and elicitation `requestedSchema`.
  #
  # ```
  # schema = MCP::Schema.build do
  #   string :vm, required: true, description: "VM name", header: "Vm"
  #   integer :timeout, minimum: 1
  #   array :tags, :string
  #   object :limits do
  #     integer :cpus
  #   end
  # end
  # ```
  #
  # It also contains a validator (`Schema.validate`) for the subset of JSON
  # Schema 2020-12 that tool schemas use in practice, and the `x-mcp-header`
  # rules of the Streamable HTTP transport (`Schema.header_paths`).
  class Schema
    # Primitive JSON Schema type names accepted by `array` and `property`.
    PRIMITIVES = {"string", "integer", "number", "boolean", "null", "object", "array"}
    # RFC 9110 `tchar`.
    TCHAR = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

    getter properties = {} of String => JSON::Any
    getter required = [] of String
    property additional_properties : Bool? = nil
    property title : String? = nil
    property description : String? = nil

    def initialize
    end

    # Builds a schema with the DSL.
    def self.build(&) : Schema
      schema = new
      with schema yield schema
      schema
    end

    # Declares a string property.
    def string(name : Symbol | String, *, required : Bool = false, description : String? = nil,
               title : String? = nil, enum values : Array(String)? = nil, format : String? = nil,
               min_length : Int32? = nil, max_length : Int32? = nil, pattern : String? = nil,
               default : String? = nil, header : String? = nil) : self
      h = base("string", title, description)
      h["enum"] = JSON::Any.new(values.map { |v| JSON::Any.new(v) }) if values
      h["format"] = JSON::Any.new(format) if format
      h["minLength"] = JSON::Any.new(min_length.to_i64) if min_length
      h["maxLength"] = JSON::Any.new(max_length.to_i64) if max_length
      h["pattern"] = JSON::Any.new(pattern) if pattern
      h["default"] = JSON::Any.new(default) if default
      h["x-mcp-header"] = JSON::Any.new(header) if header
      add(name, h, required)
    end

    # Declares an integer property.
    def integer(name : Symbol | String, *, required : Bool = false, description : String? = nil,
                title : String? = nil, minimum : Int? = nil, maximum : Int? = nil,
                default : Int? = nil, header : String? = nil) : self
      h = base("integer", title, description)
      h["minimum"] = JSON::Any.new(minimum.to_i64) if minimum
      h["maximum"] = JSON::Any.new(maximum.to_i64) if maximum
      h["default"] = JSON::Any.new(default.to_i64) if default
      h["x-mcp-header"] = JSON::Any.new(header) if header
      add(name, h, required)
    end

    # Declares a number (float) property. `x-mcp-header` is not permitted on
    # numbers.
    def number(name : Symbol | String, *, required : Bool = false, description : String? = nil,
               title : String? = nil, minimum : Number? = nil, maximum : Number? = nil,
               default : Number? = nil) : self
      h = base("number", title, description)
      h["minimum"] = JSON::Any.new(minimum.to_f64) if minimum
      h["maximum"] = JSON::Any.new(maximum.to_f64) if maximum
      h["default"] = JSON::Any.new(default.to_f64) if default
      add(name, h, required)
    end

    # Declares a boolean property.
    def boolean(name : Symbol | String, *, required : Bool = false, description : String? = nil,
                title : String? = nil, default : Bool? = nil, header : String? = nil) : self
      h = base("boolean", title, description)
      h["default"] = JSON::Any.new(default) unless default.nil?
      h["x-mcp-header"] = JSON::Any.new(header) if header
      add(name, h, required)
    end

    # Declares an array of primitive items (`:string`, `:integer`, ...).
    def array(name : Symbol | String, of : Symbol | String = :string, *, required : Bool = false,
              description : String? = nil, title : String? = nil, enum values : Array(String)? = nil,
              min_items : Int32? = nil, max_items : Int32? = nil, unique_items : Bool? = nil) : self
      type = of.to_s
      raise ArgumentError.new("unknown item type #{type.inspect}") unless PRIMITIVES.includes?(type)
      items = {"type" => JSON::Any.new(type)}
      items["enum"] = JSON::Any.new(values.map { |v| JSON::Any.new(v) }) if values
      array_property(name, JSON::Any.new(items), required, description, title, min_items, max_items, unique_items)
    end

    # Declares an array of objects; the block describes the item object.
    def array(name : Symbol | String, *, required : Bool = false, description : String? = nil,
              title : String? = nil, min_items : Int32? = nil, max_items : Int32? = nil,
              unique_items : Bool? = nil, &) : self
      item = Schema.new
      with item yield item
      array_property(name, item.to_any, required, description, title, min_items, max_items, unique_items)
    end

    # Declares a nested object; the block describes its properties.
    def object(name : Symbol | String, *, required : Bool = false, description : String? = nil,
               title : String? = nil, &) : self
      nested = Schema.new
      with nested yield nested
      nested.title = title
      nested.description = description
      add(name, nested.to_any.as_h, required)
    end

    # Declares a property from a raw JSON Schema.
    def property(name : Symbol | String, schema : JSON::Any | Hash(String, JSON::Any), *, required : Bool = false) : self
      h = schema.is_a?(JSON::Any) ? (schema.as_h? || raise ArgumentError.new("schema must be an object")) : schema
      add(name, h.dup, required)
    end

    # Forbids (or allows) properties that are not declared.
    def strict(value : Bool = true) : self
      @additional_properties = !value
      self
    end

    def empty? : Bool
      properties.empty?
    end

    # The schema as a JSON value.
    def to_any : JSON::Any
      h = {"type" => JSON::Any.new("object")}
      if t = title
        h["title"] = JSON::Any.new(t)
      end
      if d = description
        h["description"] = JSON::Any.new(d)
      end
      if properties.empty? && additional_properties.nil?
        h["additionalProperties"] = JSON::Any.new(false)
        return JSON::Any.new(h)
      end
      h["properties"] = JSON::Any.new(properties.dup)
      h["required"] = JSON::Any.new(required.map { |r| JSON::Any.new(r) }) unless required.empty?
      ap = additional_properties
      h["additionalProperties"] = JSON::Any.new(ap) unless ap.nil?
      JSON::Any.new(h)
    end

    def to_json(json : JSON::Builder) : Nil
      to_any.to_json(json)
    end

    private def base(type : String, title : String?, description : String?) : Hash(String, JSON::Any)
      h = {"type" => JSON::Any.new(type)}
      h["title"] = JSON::Any.new(title) if title
      h["description"] = JSON::Any.new(description) if description
      h
    end

    private def array_property(name, items : JSON::Any, required, description, title, min_items, max_items, unique_items) : self
      h = base("array", title, description)
      h["items"] = items
      h["minItems"] = JSON::Any.new(min_items.to_i64) if min_items
      h["maxItems"] = JSON::Any.new(max_items.to_i64) if max_items
      h["uniqueItems"] = JSON::Any.new(unique_items) unless unique_items.nil?
      add(name, h, required)
    end

    private def add(name : Symbol | String, h : Hash(String, JSON::Any), required : Bool) : self
      key = name.to_s
      raise ArgumentError.new("duplicate property #{key.inspect}") if properties.has_key?(key)
      properties[key] = JSON::Any.new(h)
      @required << key if required
      self
    end

    # ---------------------------------------------------------------------
    # x-mcp-header
    # ---------------------------------------------------------------------

    # A tool parameter mirrored into an `Mcp-Param-{name}` HTTP header.
    record HeaderParam, path : Array(String), name : String, type : String

    # Returns the `x-mcp-header` parameters of an `inputSchema`, raising
    # `ArgumentError` when an annotation violates the Streamable HTTP rules
    # (empty, not a token, duplicate, non-primitive or `number` type, or not
    # statically reachable through `properties` only).
    def self.header_paths(schema : JSON::Any) : Array(HeaderParam)
      found = [] of HeaderParam
      walk_headers(schema, [] of String, true, found)
      seen = Set(String).new
      found.each do |param|
        lower = param.name.downcase
        raise ArgumentError.new("duplicate x-mcp-header #{param.name.inspect}") unless seen.add?(lower)
      end
      found
    end

    # Like `header_paths` but returns the error message instead of raising.
    def self.header_error(schema : JSON::Any) : String?
      header_paths(schema)
      nil
    rescue ex : ArgumentError
      ex.message
    end

    private def self.walk_headers(node : JSON::Any, path : Array(String), reachable : Bool, found : Array(HeaderParam)) : Nil
      case raw = node.raw
      when Hash
        if header = raw["x-mcp-header"]?
          name = header.as_s?
          raise ArgumentError.new("x-mcp-header must be a string") unless name
          raise ArgumentError.new("x-mcp-header must not be empty") if name.empty?
          raise ArgumentError.new("x-mcp-header #{name.inspect} is not a valid header token") unless name.matches?(TCHAR)
          if !reachable || path.empty?
            raise ArgumentError.new("x-mcp-header #{name.inspect} is not statically reachable through properties")
          end
          type = raw["type"]?.try(&.as_s?)
          unless type && {"string", "integer", "boolean"}.includes?(type)
            raise ArgumentError.new("x-mcp-header #{name.inspect} must be on a string, integer or boolean property")
          end
          found << HeaderParam.new(path.dup, name, type)
        end
        raw.each do |key, value|
          next if key == "x-mcp-header"
          if key == "properties" && (props = value.as_h?)
            props.each do |prop_name, prop_schema|
              walk_headers(prop_schema, path + [prop_name], reachable, found)
            end
          else
            walk_headers(value, path, false, found)
          end
        end
      when Array
        raw.each { |item| walk_headers(item, path, false, found) }
      end
    end

    # ---------------------------------------------------------------------
    # Validation
    # ---------------------------------------------------------------------

    # Validates *value* against *schema* and returns a list of human-readable
    # problems (empty when valid).
    #
    # Supported keywords: `type`, `enum`, `const`, `properties`, `required`,
    # `additionalProperties`, `items`, `minItems`, `maxItems`, `uniqueItems`,
    # `minimum`, `maximum`, `exclusiveMinimum`, `exclusiveMaximum`,
    # `minLength`, `maxLength`, `pattern`, `anyOf`, `oneOf`, `allOf`, `not`.
    # Unknown keywords (including `$ref` and `format`) are ignored.
    def self.validate(schema : JSON::Any, value : JSON::Any, path : String = "$") : Array(String)
      errors = [] of String
      validate_into(schema, value, path, errors)
      errors
    end

    def self.valid?(schema : JSON::Any, value : JSON::Any) : Bool
      validate(schema, value).empty?
    end

    private def self.validate_into(schema : JSON::Any, value : JSON::Any, path : String, errors : Array(String)) : Nil
      if (bool = schema.raw).is_a?(Bool)
        errors << "#{path}: no value is allowed" unless bool
        return
      end
      s = schema.as_h? || return

      if type = s["type"]?
        types = type.as_a?.try(&.compact_map(&.as_s?)) || [type.as_s? || ""]
        unless types.any? { |t| type_matches?(t, value) }
          errors << "#{path}: expected #{types.join(" or ")}, got #{type_name(value)}"
          return
        end
      end

      if choices = s["enum"]?.try(&.as_a?)
        errors << "#{path}: must be one of #{choices.map(&.to_json).join(", ")}" unless choices.any? { |c| json_equal?(c, value) }
      end
      if (const = s["const"]?) && !json_equal?(const, value)
        errors << "#{path}: must be #{const.to_json}"
      end

      case raw = value.raw
      when Hash
        validate_object(s, raw, path, errors)
      when Array
        validate_array(s, raw, path, errors)
      when String
        if (min = s["minLength"]?.try(&.as_i64?)) && raw.size < min
          errors << "#{path}: must be at least #{min} characters"
        end
        if (max = s["maxLength"]?.try(&.as_i64?)) && raw.size > max
          errors << "#{path}: must be at most #{max} characters"
        end
        if (pattern = s["pattern"]?.try(&.as_s?)) && !Regex.new(pattern).matches?(raw)
          errors << "#{path}: must match #{pattern}"
        end
      when Int64, Float64
        num = raw.to_f64
        if (min = number_of(s["minimum"]?)) && num < min
          errors << "#{path}: must be >= #{fmt(min)}"
        end
        if (max = number_of(s["maximum"]?)) && num > max
          errors << "#{path}: must be <= #{fmt(max)}"
        end
        if (min = number_of(s["exclusiveMinimum"]?)) && num <= min
          errors << "#{path}: must be > #{fmt(min)}"
        end
        if (max = number_of(s["exclusiveMaximum"]?)) && num >= max
          errors << "#{path}: must be < #{fmt(max)}"
        end
      end

      if all = s["allOf"]?.try(&.as_a?)
        all.each { |sub| validate_into(sub, value, path, errors) }
      end
      if any = s["anyOf"]?.try(&.as_a?)
        errors << "#{path}: does not match any allowed schema" unless any.any? { |sub| valid?(sub, value) }
      end
      if one = s["oneOf"]?.try(&.as_a?)
        matches = one.count { |sub| valid?(sub, value) }
        errors << "#{path}: must match exactly one schema (matched #{matches})" unless matches == 1
      end
      if (neg = s["not"]?) && valid?(neg, value)
        errors << "#{path}: must not match the excluded schema"
      end
    end

    private def self.validate_object(s, raw : Hash(String, JSON::Any), path, errors) : Nil
      props = s["properties"]?.try(&.as_h?) || {} of String => JSON::Any
      s["required"]?.try(&.as_a?).try &.each do |req|
        name = req.as_s? || next
        errors << "#{path}: missing required property #{name.inspect}" unless raw.has_key?(name)
      end
      additional = s["additionalProperties"]?
      raw.each do |key, item|
        child = "#{path}.#{key}"
        if sub = props[key]?
          validate_into(sub, item, child, errors)
        elsif additional
          if additional.raw == false
            errors << "#{path}: unexpected property #{key.inspect}"
          elsif additional.as_h?
            validate_into(additional, item, child, errors)
          end
        end
      end
    end

    private def self.validate_array(s, raw : Array(JSON::Any), path, errors) : Nil
      if (min = s["minItems"]?.try(&.as_i64?)) && raw.size < min
        errors << "#{path}: must have at least #{min} items"
      end
      if (max = s["maxItems"]?.try(&.as_i64?)) && raw.size > max
        errors << "#{path}: must have at most #{max} items"
      end
      if s["uniqueItems"]?.try(&.as_bool?)
        seen = Set(String).new
        raw.each do |item|
          unless seen.add?(canonical_json(item))
            errors << "#{path}: items must be unique"
            break
          end
        end
      end
      if items = s["items"]?
        raw.each_with_index { |item, i| validate_into(items, item, "#{path}[#{i}]", errors) }
      end
    end

    private def self.type_matches?(type : String, value : JSON::Any) : Bool
      case type
      when "string"  then value.raw.is_a?(String)
      when "integer" then value.raw.is_a?(Int64) || (value.raw.is_a?(Float64) && value.as_f == value.as_f.round && value.as_f.finite?)
      when "number"  then value.raw.is_a?(Int64) || value.raw.is_a?(Float64)
      when "boolean" then value.raw.is_a?(Bool)
      when "null"    then value.raw.nil?
      when "object"  then value.raw.is_a?(Hash)
      when "array"   then value.raw.is_a?(Array)
      else                true
      end
    end

    private def self.type_name(value : JSON::Any) : String
      case value.raw
      when String  then "string"
      when Int64   then "integer"
      when Float64 then "number"
      when Bool    then "boolean"
      when Nil     then "null"
      when Hash    then "object"
      else              "array"
      end
    end

    private def self.number_of(any : JSON::Any?) : Float64?
      return unless any
      case raw = any.raw
      when Int64, Float64 then raw.to_f64
      end
    end

    private def self.fmt(value : Float64) : String
      value == value.round ? value.to_i64.to_s : value.to_s
    end

    private def self.json_equal?(a : JSON::Any, b : JSON::Any) : Bool
      canonical_json(a) == canonical_json(b)
    end

    # Serializes JSON with object keys sorted, so equal values serialize
    # equally. Integral floats are written as integers (`1.0 == 1`).
    def self.canonical_json(any : JSON::Any) : String
      JSON.build { |json| write_canonical(json, any) }
    end

    private def self.write_canonical(json : JSON::Builder, any : JSON::Any) : Nil
      case raw = any.raw
      when Hash
        json.object do
          raw.keys.sort!.each do |k|
            json.field(k) { write_canonical(json, raw[k]) }
          end
        end
      when Array
        json.array { raw.each { |v| write_canonical(json, v) } }
      when Float64
        if raw.finite? && raw == raw.round && raw.abs < 9.007199254740992e15
          json.number(raw.to_i64)
        else
          json.number(raw)
        end
      else
        any.to_json(json)
      end
    end

    # Raises `ArgumentError` unless *schema* is a flat object of primitive
    # properties, as elicitation `requestedSchema` requires.
    def self.check_elicitation!(schema : JSON::Any) : Nil
      s = schema.as_h? || raise ArgumentError.new("requestedSchema must be an object schema")
      raise ArgumentError.new("requestedSchema must have type object") unless s["type"]?.try(&.as_s?) == "object"
      (s["properties"]?.try(&.as_h?) || {} of String => JSON::Any).each do |name, prop|
        type = prop["type"]?.try(&.as_s?)
        ok = case type
             when "string", "number", "integer", "boolean" then true
             when "array"
               items = prop["items"]?.try(&.as_h?)
               !items.nil? && (items.has_key?("enum") || items.has_key?("anyOf"))
             else false
             end
        raise ArgumentError.new("elicitation property #{name.inspect} must be a primitive or enum array") unless ok
      end
    end
  end
end
