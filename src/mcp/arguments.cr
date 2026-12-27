module MCP
  # The integer *value* stands for, or `nil` if it has a fraction or does not
  # fit 64 bits.
  # :nodoc:
  def self.integral?(value : Float64) : Int64?
    value.to_i64 if value == value.round && -9.223372036854775808e18 <= value < 9.223372036854775808e18
  end

  # The arguments of a tool call, already validated against the tool's
  # `inputSchema`.
  struct Arguments
    getter raw : Hash(String, JSON::Any)

    def initialize(@raw : Hash(String, JSON::Any) = {} of String => JSON::Any)
    end

    def [](key : String | Symbol) : JSON::Any
      @raw[key.to_s]? || raise KeyError.new("missing argument #{key.to_s.inspect}")
    end

    # The argument, or `nil` when absent or `null`.
    def []?(key : String | Symbol) : JSON::Any?
      value = @raw[key.to_s]?
      value.nil? || value.raw.nil? ? nil : value
    end

    def has_key?(key : String | Symbol) : Bool
      !self[key]?.nil?
    end

    def string(key : String | Symbol) : String
      self[key].as_s
    end

    def string?(key : String | Symbol) : String?
      self[key]?.try &.as_s?
    end

    def int(key : String | Symbol) : Int64
      int?(key) || raise KeyError.new("argument #{key.to_s.inspect} is not an integer")
    end

    def int?(key : String | Symbol) : Int64?
      value = self[key]? || return
      case raw = value.raw
      when Int64   then raw
      when Float64 then MCP.integral?(raw)
      end
    end

    def float(key : String | Symbol) : Float64
      float?(key) || raise KeyError.new("argument #{key.to_s.inspect} is not a number")
    end

    def float?(key : String | Symbol) : Float64?
      value = self[key]? || return
      case raw = value.raw
      when Int64, Float64 then raw.to_f64
      end
    end

    def bool(key : String | Symbol) : Bool
      v = bool?(key)
      raise KeyError.new("argument #{key.to_s.inspect} is not a boolean") if v.nil?
      v
    end

    def bool?(key : String | Symbol) : Bool?
      self[key]?.try &.as_bool?
    end

    def array?(key : String | Symbol) : Array(JSON::Any)?
      self[key]?.try &.as_a?
    end

    def hash?(key : String | Symbol) : Hash(String, JSON::Any)?
      self[key]?.try &.as_h?
    end

    # Deserializes an argument into *type* (anything with `from_json`).
    def decode(key : String | Symbol, type : T.class) : T forall T
      T.from_json(self[key].to_json)
    end

    def to_h : Hash(String, JSON::Any)
      @raw
    end

    def to_json(json : JSON::Builder) : Nil
      @raw.to_json(json)
    end
  end
end
