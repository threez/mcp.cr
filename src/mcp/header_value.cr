module MCP
  # Encoding of values mirrored into Streamable HTTP headers (`Mcp-Name`,
  # `Mcp-Param-*`), including the `=?base64?...?=` sentinel form.
  module HeaderValue
    PREFIX = "=?base64?"
    # 2^53 - 1
    MAX_SAFE_INTEGER = 9_007_199_254_740_991_i64
    SUFFIX           = "?="
    CANONICAL_BASE64 = /\A(?:[A-Za-z0-9+\/]{4})*(?:[A-Za-z0-9+\/]{2}==|[A-Za-z0-9+\/]{3}=)?\z/

    # Encodes a string for a header, using the Base64 sentinel when it is not
    # plain visible ASCII, has leading/trailing whitespace, or looks like the
    # sentinel itself.
    def self.encode(value : String) : String
      if safe?(value) && !sentinel?(value)
        value
      else
        "#{PREFIX}#{Base64.strict_encode(value)}#{SUFFIX}"
      end
    end

    # Encodes a JSON primitive (string, integer, boolean) for a header.
    def self.encode(value : JSON::Any) : String?
      case raw = value.raw
      when String  then encode(raw)
      when Int64   then raw.to_s
      when Float64 then MCP.integral?(raw).try(&.to_s)
      when Bool    then raw.to_s
      end
    end

    # Decodes a header value. Returns `nil` if it contains invalid characters
    # or is a malformed Base64 sentinel.
    def self.decode(value : String) : String?
      return unless value.each_char.all? { |c| c == '\t' || (' ' <= c <= '~') }
      if sentinel?(value)
        encoded = value[PREFIX.size...(value.size - SUFFIX.size)]
        # Only canonical, padded standard Base64 is accepted.
        return unless encoded.matches?(CANONICAL_BASE64)
        begin
          bytes = Base64.decode(encoded)
        rescue Base64::Error
          return
        end
        return unless Base64.strict_encode(bytes) == encoded
        decoded = String.new(bytes)
        decoded.valid_encoding? ? decoded : nil
      else
        value
      end
    end

    def self.sentinel?(value : String) : Bool
      value.size >= PREFIX.size + SUFFIX.size && value.starts_with?(PREFIX) && value.ends_with?(SUFFIX)
    end

    # Plain visible ASCII (and inner spaces/tabs) without surrounding
    # whitespace.
    def self.safe?(value : String) : Bool
      return true if value.empty?
      return false if value[0].whitespace? || value[-1].whitespace?
      value.each_char.all? { |c| c == '\t' || (' ' <= c <= '~') }
    end

    # Whether the header value *header* (raw, possibly encoded) represents the
    # JSON body value *body*. Integers compare numerically.
    def self.matches?(header : String, body : JSON::Any) : Bool
      decoded = decode(header) || return false
      case raw = body.raw
      when String then decoded == raw
      when Bool   then decoded == raw.to_s
      when Int64, Float64
        # Plain decimal only (no hex, exponent or sign tricks), within the
        # range JavaScript integers can represent exactly.
        return false unless decoded.matches?(/\A-?\d+(\.\d+)?\z/)
        return false unless -MAX_SAFE_INTEGER <= raw <= MAX_SAFE_INTEGER
        num = decoded.to_f64? || return false
        num == raw.to_f64
      else
        false
      end
    end
  end
end
