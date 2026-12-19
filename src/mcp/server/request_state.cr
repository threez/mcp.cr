require "openssl/cipher"

module MCP
  class Server
    # Seals and opens the opaque `requestState` of multi round-trip requests
    # (MRTR).
    #
    # The state carries the input responses gathered in earlier rounds plus
    # the handler's own `Context#state`. It is encrypted (AES-256-CTR) and
    # authenticated (HMAC-SHA256, encrypt-then-MAC, keys derived from the
    # server secret), and bound to the server name, the method, a digest of
    # the request parameters, the principal and an expiry. A client can
    # neither read, forge nor replay it against another request, principal
    # or server. Every rejection yields the same error.
    class RequestState
      VERSION = 2
      # Minimum length of the server secret.
      MIN_SECRET_SIZE = 32
      IV_SIZE         = 16

      record Payload,
        responses : Hash(String, JSON::Any),
        state : Hash(String, JSON::Any)

      @enc_key : Bytes
      @mac_key : Bytes

      def initialize(secret : Bytes, @ttl : Time::Span, @audience : String = "")
        if secret.size < MIN_SECRET_SIZE
          raise ArgumentError.new("request state secret must be at least #{MIN_SECRET_SIZE} bytes")
        end
        @enc_key = OpenSSL::HMAC.digest(:sha256, secret, "mcp.cr request state encryption")
        @mac_key = OpenSSL::HMAC.digest(:sha256, secret, "mcp.cr request state authentication")
      end

      def encode(method : String, params : Hash(String, JSON::Any), principal : String?,
                 responses : Hash(String, JSON::Any), state : Hash(String, JSON::Any)) : String
        body = JSON.build do |json|
          json.object do
            json.field "a", @audience
            json.field "m", method
            json.field "d", RequestState.digest(params)
            json.field "p", principal_digest(principal)
            json.field "e", (Time.utc + @ttl).to_unix
            json.field "r", responses
            json.field "s", state
          end
        end
        iv = Random::Secure.random_bytes(IV_SIZE)
        sealed = IO::Memory.new
        sealed.write_byte(VERSION.to_u8)
        sealed.write(iv)
        sealed.write(crypt(iv, body.to_slice))
        bytes = sealed.to_slice
        "#{Base64.urlsafe_encode(bytes, padding: false)}.#{Base64.urlsafe_encode(mac(bytes), padding: false)}"
      end

      # Verifies and decrypts *token*. Raises `MCP::Error` (invalid params,
      # always the same message) if it was tampered with, expired, or belongs
      # to another request, principal or server.
      def decode(token : String, method : String, params : Hash(String, JSON::Any), principal : String?) : Payload
        encoded, dot, signature = token.rpartition('.')
        invalid! if dot.empty? || encoded.empty?
        bytes = Base64.decode(encoded) rescue invalid!
        expected = Base64.decode(signature) rescue invalid!
        invalid! unless Crypto::Subtle.constant_time_compare(mac(bytes), expected)
        invalid! unless bytes.size > IV_SIZE + 1 && bytes[0] == VERSION
        iv = bytes[1, IV_SIZE]
        data = begin
          JSON.parse(String.new(crypt(iv, bytes[(1 + IV_SIZE)..]))).as_h
        rescue
          invalid!
        end
        invalid! unless data["a"]?.try(&.as_s?) == @audience
        invalid! unless data["m"]?.try(&.as_s?) == method
        invalid! unless data["d"]?.try(&.as_s?) == RequestState.digest(params)
        invalid! unless data["p"]?.try(&.as_s?) == principal_digest(principal)
        expiry = data["e"]?.try(&.as_i64?) || invalid!
        invalid! if Time.utc.to_unix > expiry
        Payload.new(data["r"]?.try(&.as_h?) || invalid!, data["s"]?.try(&.as_h?) || invalid!)
      end

      # Digest of the parameters that identify a request: everything except
      # `_meta`, `inputResponses` and `requestState`.
      def self.digest(params : Hash(String, JSON::Any)) : String
        relevant = params.reject { |k, _| {"_meta", "inputResponses", "requestState"}.includes?(k) }
        Digest::SHA256.hexdigest(Schema.canonical_json(JSON::Any.new(relevant)))
      end

      private def crypt(iv : Bytes, data : Bytes) : Bytes
        cipher = OpenSSL::Cipher.new("aes-256-ctr")
        cipher.encrypt # CTR mode: encryption and decryption are the same
        cipher.key = @enc_key
        cipher.iv = iv
        io = IO::Memory.new
        io.write(cipher.update(data))
        io.write(cipher.final)
        io.to_slice
      end

      private def mac(data : Bytes) : Bytes
        OpenSSL::HMAC.digest(:sha256, @mac_key, data)
      end

      private def principal_digest(principal : String?) : String
        # "\u0000" keeps "no principal" distinct from the empty principal.
        Digest::SHA256.hexdigest(principal.nil? ? "\u0000anonymous" : "p:#{principal}")
      end

      private def invalid! : NoReturn
        raise MCP::Error.invalid_params("invalid requestState")
      end
    end
  end
end
