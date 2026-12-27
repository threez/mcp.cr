module MCP
  # A JSON-RPC request id. MCP forbids `null` ids.
  alias RequestId = Int64 | String

  # JSON-RPC and MCP error codes.
  module ErrorCode
    PARSE_ERROR      = -32700
    INVALID_REQUEST  = -32600
    METHOD_NOT_FOUND = -32601
    INVALID_PARAMS   = -32602
    INTERNAL_ERROR   = -32603

    # 2026-07-28: an HTTP header does not match the body, or is missing/malformed.
    HEADER_MISMATCH = -32020
    # 2026-07-28: the request needs a client capability that was not declared.
    MISSING_REQUIRED_CLIENT_CAPABILITY = -32021
    # 2026-07-28: the requested protocol version is not supported.
    UNSUPPORTED_PROTOCOL_VERSION = -32022
    # 2025-11-25 only: the request needs a URL elicitation to complete
    # first. Must not be emitted in the modern era.
    URL_ELICITATION_REQUIRED = -32042
  end

  # Raise an `MCP::Error` anywhere in a handler to answer the request with a
  # JSON-RPC error instead of a result.
  #
  # Tool *execution* failures should not use this; return
  # `MCP::ToolResult.error` (or raise any other exception) so the model sees
  # the failure as an `isError` result.
  class Error < Exception
    getter code : Int32
    getter data : JSON::Any?
    # HTTP status the Streamable HTTP transport answers with, when the error
    # is the final reply (`nil` means 200).
    getter http_status : Int32?
    # The id of the request the error belongs to, when it could be read
    # (set while parsing malformed requests).
    property request_id : RequestId? = nil
    # A `WWW-Authenticate` challenge the HTTP transport sends with the error.
    property www_authenticate : String? = nil

    def initialize(@code : Int32, message : String, @data : JSON::Any? = nil, @http_status : Int32? = nil)
      super(message)
    end

    def self.invalid_params(message : String, data : JSON::Any? = nil, http_status : Int32? = nil) : Error
      new(ErrorCode::INVALID_PARAMS, message, data, http_status)
    end

    def self.invalid_request(message : String) : Error
      new(ErrorCode::INVALID_REQUEST, message, nil, 400)
    end

    def self.method_not_found(method : String, http_status : Int32? = nil) : Error
      new(ErrorCode::METHOD_NOT_FOUND, "Method not found: #{method}", nil, http_status)
    end

    def self.internal(message : String = "Internal error") : Error
      new(ErrorCode::INTERNAL_ERROR, message)
    end

    def self.header_mismatch(message : String) : Error
      new(ErrorCode::HEADER_MISMATCH, "Header mismatch: #{message}", nil, 400)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "code", code
        json.field "message", message || ""
        if d = data
          json.field "data", d
        end
      end
    end
  end

  # JSON-RPC 2.0 framing.
  module JSONRPC
    VERSION = "2.0"

    # A request: has an `id` and a `method`.
    struct Request
      getter id : RequestId
      getter method : String
      getter params : Hash(String, JSON::Any)?

      def initialize(@id : RequestId, @method : String, @params : Hash(String, JSON::Any)? = nil)
      end

      # The params, or an empty hash.
      def params! : Hash(String, JSON::Any)
        @params || {} of String => JSON::Any
      end

      # The `_meta` object of the params, if any.
      def meta : Hash(String, JSON::Any)?
        params.try &.["_meta"]?.try &.as_h?
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "jsonrpc", VERSION
          json.field "id", id
          json.field "method", method
          if p = params
            json.field "params", p
          end
        end
      end
    end

    # A notification: has a `method` but no `id`.
    struct Notification
      getter method : String
      getter params : Hash(String, JSON::Any)?

      def initialize(@method : String, @params : Hash(String, JSON::Any)? = nil)
      end

      def params! : Hash(String, JSON::Any)
        @params || {} of String => JSON::Any
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "jsonrpc", VERSION
          json.field "method", method
          if p = params
            json.field "params", p
          end
        end
      end
    end

    # The error member of an error response.
    struct ErrorObject
      getter code : Int32
      getter message : String
      getter data : JSON::Any?

      def initialize(@code : Int32, @message : String, @data : JSON::Any? = nil)
      end

      def to_error(http_status : Int32? = nil) : MCP::Error
        MCP::Error.new(code, message, data, http_status)
      end
    end

    # A result or error response.
    struct Response
      getter id : RequestId?
      getter result : JSON::Any?
      getter error : ErrorObject?

      def initialize(@id : RequestId?, @result : JSON::Any? = nil, @error : ErrorObject? = nil)
      end

      def error? : Bool
        !@error.nil?
      end

      # The result as a hash, raising `MCP::Error` for error responses.
      def result! : Hash(String, JSON::Any)
        if e = error
          raise e.to_error
        end
        result.try(&.as_h?) || {} of String => JSON::Any
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "jsonrpc", VERSION
          if i = id
            json.field "id", i
          end
          if e = error
            json.field "error" do
              MCP::Error.new(e.code, e.message, e.data).to_json(json)
            end
          else
            json.field("result", result || JSON::Any.new({} of String => JSON::Any))
          end
        end
      end
    end

    alias Message = Request | Notification | Response

    # Parses a single message or a batch (array) of messages.
    #
    # Raises `MCP::Error` with `PARSE_ERROR` for malformed JSON and
    # `INVALID_REQUEST` for JSON that is not a JSON-RPC message.
    def self.parse(raw : String) : Message | Array(Message)
      any = begin
        JSON.parse(raw)
      rescue ex : JSON::ParseException
        raise MCP::Error.new(ErrorCode::PARSE_ERROR, "Parse error: #{ex.message}", nil, 400)
      end
      if arr = any.as_a?
        raise MCP::Error.invalid_request("Empty batch") if arr.empty?
        arr.map { |item| from_any(item) }
      else
        from_any(any)
      end
    end

    # Validates and converts one decoded JSON value into a message.
    def self.from_any(any : JSON::Any) : Message
      obj = any.as_h? || raise MCP::Error.invalid_request("Message must be a JSON object")
      readable_id = case raw = obj["id"]?.try(&.raw)
                    when String, Int64 then raw
                    end
      begin
        message_from(obj)
      rescue ex : MCP::Error
        ex.request_id ||= readable_id
        raise ex
      end
    end

    private def self.message_from(obj : Hash(String, JSON::Any)) : Message
      unless obj["jsonrpc"]?.try(&.as_s?) == VERSION
        raise MCP::Error.invalid_request(%(Message must have "jsonrpc": "2.0"))
      end
      id = obj.has_key?("id") ? parse_id(obj["id"]) : nil

      if method_any = obj["method"]?
        method = method_any.as_s? || raise MCP::Error.invalid_request("method must be a string")
        params = nil
        if p = obj["params"]?
          params = p.as_h? || raise MCP::Error.invalid_request("params must be an object")
        end
        if obj.has_key?("id")
          raise MCP::Error.invalid_request("id must not be null") if id.nil?
          Request.new(id, method, params)
        else
          Notification.new(method, params)
        end
      elsif obj.has_key?("result") || obj.has_key?("error")
        if err = obj["error"]?
          eh = err.as_h? || raise MCP::Error.invalid_request("error must be an object")
          code = eh["code"]?.try(&.as_i64?) || raise MCP::Error.invalid_request("error.code must be an integer")
          raise MCP::Error.invalid_request("error.code is out of range") unless Int32::MIN <= code <= Int32::MAX
          message = eh["message"]?.try(&.as_s?) || ""
          Response.new(id, nil, ErrorObject.new(code.to_i32, message, eh["data"]?))
        else
          raise MCP::Error.invalid_request("Response must have an id") if id.nil?
          Response.new(id, obj["result"])
        end
      else
        raise MCP::Error.invalid_request("Message must have a method, result or error")
      end
    end

    private def self.parse_id(any : JSON::Any) : RequestId?
      case raw = any.raw
      when String then raw
      when Int64  then raw
      when Nil    then nil
      else
        raise MCP::Error.invalid_request("id must be a string or an integer")
      end
    end

    # Serializes a result response.
    def self.result(id : RequestId, result : Hash(String, JSON::Any)) : String
      Response.new(id, JSON::Any.new(result)).to_json
    end

    # Serializes an error response. `id` is omitted when unknown.
    def self.error(id : RequestId?, error : MCP::Error) : String
      JSON.build do |json|
        json.object do
          json.field "jsonrpc", VERSION
          json.field "id", id if id
          json.field "error" { error.to_json(json) }
        end
      end
    end

    # Serializes a notification.
    def self.notification(method : String, params : Hash(String, JSON::Any)? = nil) : String
      Notification.new(method, params).to_json
    end

    # Serializes a request.
    def self.request(id : RequestId, method : String, params : Hash(String, JSON::Any)? = nil) : String
      Request.new(id, method, params).to_json
    end
  end
end
