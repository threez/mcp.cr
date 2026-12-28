module MCP
  # An MCP server: a registry of tools, resources, resource templates,
  # prompts and completions, plus the protocol logic for both eras.
  #
  # Build one with the DSL (`Server.build`), then serve it over stdio
  # (`#run_stdio`) or HTTP (`HTTPHandler`).
  class Server
    # The transport a request arrived on.
    enum TransportKind
      Stdio
      HTTP
      Memory
    end

    # What the transport knows about the peer of one request.
    struct Peer
      getter transport : TransportKind
      getter outbound : Outbound
      getter cancel : CancelToken
      # stdio/memory: the connection's session; HTTP: the session named by
      # `Mcp-Session-Id`.
      getter session : Session?
      getter principal : String?
      getter http_request : HTTP::Request?
      # HTTP: the `MCP-Protocol-Version` header.
      getter header_version : String?
      # HTTP: whether `initialize` creates a session.
      getter? stateful : Bool

      def initialize(@transport : TransportKind, @outbound : Outbound, @cancel : CancelToken = CancelToken.new,
                     @session : Session? = nil, @principal : String? = nil,
                     @http_request : HTTP::Request? = nil, @header_version : String? = nil,
                     @stateful : Bool = true)
      end
    end

    # The server's answer to one request.
    struct Reply
      # The serialized response, or `nil` when nothing must be sent
      # (cancelled request).
      getter body : String?
      getter status : Int32
      # A legacy HTTP session created by `initialize`.
      getter session : Session?
      # A `WWW-Authenticate` challenge to send (HTTP).
      getter www_authenticate : String?
      # The JSON-RPC code when the request was answered with an error.
      getter error_code : Int32?

      def initialize(@body : String?, @status : Int32 = 200, @session : Session? = nil,
                     @www_authenticate : String? = nil, @error_code : Int32? = nil)
      end

      def self.none : Reply
        new(nil)
      end
    end

    getter info : Protocol::Implementation
    property instructions : String?
    # Freshness hint for cacheable results (`ttlMs`).
    property cache_ttl : Time::Span = Time::Span.zero
    # `"public"` (shareable across users) or `"private"`.
    property cache_scope : String = "private"
    # Items per page for list results (`nil`: everything on one page).
    property page_size : Int32? = nil
    # How long a legacy server-to-client request may wait for its answer.
    property input_timeout : Time::Span = 10.minutes
    # Lifetime of MRTR `requestState` tokens.
    property request_state_ttl : Time::Span = 1.hour
    # Maximum number of concurrent `subscriptions/listen` streams.
    property max_subscriptions : Int32 = 1000
    # Interval of keep-alives on long-lived streams.
    property keepalive_interval : Time::Span = 15.seconds
    # Whether the (deprecated) logging capability is offered.
    property? logging : Bool = true
    # Protocol revisions this server accepts (default: all).
    property protocol_versions : Array(String) = Protocol::ALL_VERSIONS.dup
    # Extra capabilities merged into the advertised ones (for example
    # `"experimental"` or `"extensions"`).
    property extra_capabilities = {} of String => JSON::Any

    getter pending = PendingRequests.new
    # How long pending or completed URL elicitations (2025-11-25) are kept.
    property url_elicitation_ttl : Time::Span = 1.hour
    @url_elicitations = {} of String => {Session?, Bool, Time}
    getter subscriptions = Subscriptions.new
    getter sessions : SessionStore

    @tools = {} of String => ToolDef
    @resources = {} of String => ResourceDef
    @templates = [] of TemplateDef
    @prompts = {} of String => PromptDef
    @completions = {} of String => CompletionHandler
    @declared = Set(String).new
    @legacy_connections = Set(Session).new
    # Replaced as a whole, so that requests can read it without a lock.
    @observers = [] of Observer
    @mutex = Mutex.new
    @secret : Bytes

    # *secret* signs MRTR `requestState`; servers behind a load balancer
    # must share it. A random one is generated otherwise.
    def initialize(name : String, version : String, *, title : String? = nil, description : String? = nil,
                   website_url : String? = nil, icons : Array(Protocol::Icon)? = nil,
                   @instructions : String? = nil, secret : Bytes | String? = nil,
                   @sessions : SessionStore = SessionStore.new)
      @info = Protocol::Implementation.new(name, version, title, description, website_url, icons)
      @secret = case secret
                when String then secret.to_slice
                when Bytes  then secret
                else             Random::Secure.random_bytes(32)
                end
      if @secret.size < RequestState::MIN_SECRET_SIZE
        raise ArgumentError.new("secret must be at least #{RequestState::MIN_SECRET_SIZE} bytes")
      end
    end

    # ---------------------------------------------------------------------
    # Registry
    # ---------------------------------------------------------------------

    # Registers a tool (replacing one with the same name).
    def add_tool(tool : Protocol::Tool, &handler : ToolHandler) : ToolDef
      add_tool(ToolDef.new(tool, handler))
    end

    # :ditto:
    def add_tool(definition : ToolDef) : ToolDef
      @mutex.synchronize { @tools[definition.tool.name] = definition }
      notify_list_changed("tools")
      definition
    end

    def remove_tool(name : String) : Bool
      removed = @mutex.synchronize { !@tools.delete(name).nil? }
      notify_list_changed("tools") if removed
      removed
    end

    def tool?(name : String) : ToolDef?
      @mutex.synchronize { @tools[name]? }
    end

    def tools : Array(Protocol::Tool)
      @mutex.synchronize { @tools.values.map(&.tool) }
    end

    # Registers a concrete resource.
    def add_resource(resource : Protocol::Resource, &handler : ResourceHandler) : ResourceDef
      definition = ResourceDef.new(resource, handler)
      @mutex.synchronize { @resources[resource.uri] = definition }
      notify_list_changed("resources")
      definition
    end

    def remove_resource(uri : String) : Bool
      removed = @mutex.synchronize { !@resources.delete(uri).nil? }
      notify_list_changed("resources") if removed
      removed
    end

    def resources : Array(Protocol::Resource)
      @mutex.synchronize { @resources.values.map(&.resource) }
    end

    # Registers a resource template.
    # Variables are checked against path traversal unless *allow_unsafe*
    # (see `UriTemplate`).
    def add_resource_template(template : Protocol::ResourceTemplate, allow_unsafe : Bool = false, &handler : TemplateHandler) : TemplateDef
      definition = TemplateDef.new(template, handler, allow_unsafe)
      @mutex.synchronize do
        @templates.reject! { |t| t.template.uri_template == template.uri_template }
        @templates << definition
      end
      notify_list_changed("resources")
      definition
    end

    def resource_templates : Array(Protocol::ResourceTemplate)
      @mutex.synchronize { @templates.map(&.template) }
    end

    # Registers a prompt.
    def add_prompt(prompt : Protocol::Prompt, &handler : PromptHandler) : PromptDef
      definition = PromptDef.new(prompt, handler)
      @mutex.synchronize { @prompts[prompt.name] = definition }
      notify_list_changed("prompts")
      definition
    end

    def remove_prompt(name : String) : Bool
      removed = @mutex.synchronize { !@prompts.delete(name).nil? }
      notify_list_changed("prompts") if removed
      removed
    end

    def prompts : Array(Protocol::Prompt)
      @mutex.synchronize { @prompts.values.map(&.prompt) }
    end

    # Registers argument completion for a prompt argument
    # (`ref_type: "ref/prompt"`, *name* = prompt name) or a resource template
    # variable (`ref_type: "ref/resource"`, *name* = URI template).
    def add_completion(ref_type : String, name : String, argument : String, &handler : CompletionHandler) : Nil
      unless {"ref/prompt", "ref/resource"}.includes?(ref_type)
        raise ArgumentError.new("ref_type must be ref/prompt or ref/resource")
      end
      @mutex.synchronize { @completions[completion_key(ref_type, name, argument)] = handler }
    end

    # Advertises a capability even while nothing is registered for it
    # (`"tools"`, `"resources"`, `"prompts"`, `"completions"`).
    def declare(capability : String | Symbol) : Nil
      @declared << capability.to_s
    end

    # The advertised server capabilities.
    def capabilities : Hash(String, JSON::Any)
      caps = {} of String => JSON::Any
      list_changed = JSON::Any.new({"listChanged" => JSON::Any.new(true)})
      @mutex.synchronize do
        caps["tools"] = list_changed if !@tools.empty? || @declared.includes?("tools")
        caps["prompts"] = list_changed if !@prompts.empty? || @declared.includes?("prompts")
        if !@resources.empty? || !@templates.empty? || @declared.includes?("resources")
          caps["resources"] = JSON::Any.new({"subscribe" => JSON::Any.new(true), "listChanged" => JSON::Any.new(true)})
        end
        caps["completions"] = empty_object if !@completions.empty? || @declared.includes?("completions")
      end
      caps["logging"] = empty_object if logging?
      caps.merge!(extra_capabilities)
      caps
    end

    # ---------------------------------------------------------------------
    # Notifications
    # ---------------------------------------------------------------------

    # Tells subscribed clients that the tool list changed. Called
    # automatically by `add_tool`/`remove_tool`.
    def notify_tools_changed : Nil
      notify_list_changed("tools")
    end

    def notify_prompts_changed : Nil
      notify_list_changed("prompts")
    end

    def notify_resources_changed : Nil
      notify_list_changed("resources")
    end

    # Tells subscribed clients that the resource at *uri* changed.
    def notify_resource_updated(uri : String) : Nil
      params = {"uri" => JSON::Any.new(uri)}
      subscriptions.each do |listener|
        listener.notify("notifications/resources/updated", params) if listener.uris.includes?(uri)
      end
      message = JSONRPC.notification("notifications/resources/updated", params)
      each_legacy_session do |session|
        session.notify(message) if session.subscriptions.includes?(uri)
      end
    end

    # Marks the URL elicitation *id* as done (call it from your callback, e.g.
    # an OAuth redirect handler) and sends `notifications/elicitation/complete`
    # to the legacy session that is waiting for it.
    def complete_url_elicitation(id : String) : Nil
      session = @mutex.synchronize do
        entry = @url_elicitations[id]?
        @url_elicitations[id] = {entry.try(&.[0]), true, Time.utc}
        entry.try(&.[0])
      end
      session.try &.notify(JSONRPC.notification("notifications/elicitation/complete",
        {"elicitationId" => JSON::Any.new(id)}))
    end

    # :nodoc:
    def url_elicitation_completed?(id : String) : Bool
      @mutex.synchronize do
        sweep_url_elicitations
        @url_elicitations[id]?.try(&.[1]) || false
      end
    end

    # :nodoc:
    def track_url_elicitation(id : String, session : Session?) : Nil
      @mutex.synchronize do
        sweep_url_elicitations
        @url_elicitations[id] = {session, false, Time.utc} unless @url_elicitations[id]?.try(&.[1])
      end
    end

    private def sweep_url_elicitations : Nil
      now = Time.utc
      @url_elicitations.reject! { |_, (_, _, at)| now - at > url_elicitation_ttl }
    end

    # Ends every `subscriptions/listen` stream gracefully (for shutdown).
    def close : Nil
      subscriptions.close_all
    end

    private def notify_list_changed(kind : String) : Nil
      method = "notifications/#{kind}/list_changed"
      subscriptions.each do |listener|
        wanted = case kind
                 when "tools"   then listener.tools?
                 when "prompts" then listener.prompts?
                 else                listener.resources?
                 end
        listener.notify(method) if wanted
      end
      message = JSONRPC.notification(method)
      each_legacy_session(&.notify(message))
    end

    private def each_legacy_session(& : Session ->) : Nil
      @mutex.synchronize { @legacy_connections.to_a }.each { |s| yield s }
      sessions.each { |s| yield s if s.stream }
    end

    # :nodoc:
    def register_connection(session : Session) : Nil
      @mutex.synchronize { @legacy_connections << session }
    end

    # :nodoc:
    def unregister_connection(session : Session) : Nil
      @mutex.synchronize { @legacy_connections.delete(session) }
    end

    # ---------------------------------------------------------------------
    # Message handling (used by transports)
    # ---------------------------------------------------------------------

    # Every method this server knows in some era. Unknown methods are
    # answered with -32601 before any envelope validation.
    KNOWN_METHODS = {"initialize", "ping", "server/discover", "subscriptions/listen", "logging/setLevel",
                     "resources/subscribe", "resources/unsubscribe", "tools/list", "tools/call",
                     "resources/list", "resources/templates/list", "resources/read", "prompts/list",
                     "prompts/get", "completion/complete"}

    # Tells *observer* about all requests from now on.
    def add_observer(observer : Observer) : Nil
      @mutex.synchronize { @observers += [observer] }
    end

    def remove_observer(observer : Observer) : Nil
      @mutex.synchronize { @observers = @observers.reject(&.same?(observer)) }
    end

    # Handles one request and returns the reply to send.
    def handle_request(request : JSONRPC::Request, peer : Peer) : Reply
      observers = @observers
      return answer(request, peer) if observers.empty?
      observers.each(&.request_started(request.method))
      started = Time.instant
      reply = answer(request, peer)
      elapsed = Time.instant - started
      outcome = if reply.error_code
                  Observer::Outcome::Error
                elsif reply.body.nil?
                  Observer::Outcome::Cancelled
                else
                  Observer::Outcome::Ok
                end
      observers.each(&.request_finished(request.method, elapsed, outcome, reply.error_code))
      reply
    end

    private def answer(request : JSONRPC::Request, peer : Peer) : Reply
      modern_claim = modern_claim?(request, peer)
      unless KNOWN_METHODS.includes?(request.method)
        raise MCP::Error.method_not_found(request.method, modern_claim && peer.transport.http? ? 404 : nil)
      end
      if request.method == "initialize"
        # `initialize` does not exist in the modern era.
        raise MCP::Error.method_not_found("initialize", peer.transport.http? ? 404 : nil) if modern_claim
        return initialize_session(request, peer)
      end
      era, version, caps, info, level, session = resolve_era(request, peer)
      ctx = Context.new(self, era, version, request.method, request.id, request.params!, caps, info,
        level, peer.principal, peer.http_request, session, peer.outbound, peer.cancel)
      result = dispatch(ctx, peer)
      return Reply.none if ctx.cancelled?
      Reply.new(JSONRPC.result(request.id, finish(result, ctx)))
    rescue ex : MCP::Error
      return Reply.none if peer.cancel.cancelled?
      Reply.new(JSONRPC.error(request.id, ex), ex.http_status || 200, nil, ex.www_authenticate, ex.code)
    rescue Cancelled
      Reply.none
    rescue ex
      # Internal errors are reported in-band (HTTP 200) without leaking the
      # exception message.
      Log.error(exception: ex) { "unhandled error in #{request.method}" }
      error = MCP::Error.internal
      Reply.new(JSONRPC.error(request.id, error), error_code: error.code)
    end

    # Handles a notification from the client. Cancellation is handled by
    # the transports, which own the in-flight requests.
    def handle_notification(notification : JSONRPC::Notification, peer : Peer) : Nil
      case notification.method
      when "notifications/initialized"
        # `initialize` already marked the session. On stdio this notification
        # may overtake it, so it must not count as the handshake.
      else
        Log.debug { "ignoring notification #{notification.method}" }
      end
    end

    # Handles a response from the client (to a legacy server-to-client
    # request).
    def handle_response(response : JSONRPC::Response) : Nil
      Log.debug { "unexpected response #{response.id.inspect}" } unless pending.resolve(response)
    end

    # The request id a `notifications/cancelled` refers to.
    def self.cancelled_id(notification : JSONRPC::Notification) : RequestId?
      return unless notification.method == "notifications/cancelled"
      case raw = notification.params!["requestId"]?.try(&.raw)
      when String, Int64 then raw
      end
    end

    # Whether the request claims the modern era (by `_meta` or, on HTTP, by
    # the protocol version header).
    private def modern_claim?(request : JSONRPC::Request, peer : Peer) : Bool
      return true if request.meta.try(&.has_key?(Protocol::META_PROTOCOL_VERSION))
      header = peer.header_version
      !header.nil? && Protocol.modern?(header)
    end

    private def resolve_era(request : JSONRPC::Request, peer : Peer)
      meta = request.meta
      if meta && (pv = meta[Protocol::META_PROTOCOL_VERSION]?)
        version = pv.as_s? || raise MCP::Error.invalid_params("#{Protocol::META_PROTOCOL_VERSION} must be a string", nil, 400)
        unless Protocol.modern?(version) && protocol_versions.includes?(version)
          raise unsupported_version(version)
        end
        caps = meta[Protocol::META_CLIENT_CAPABILITIES]?
        unless caps && caps.as_h?
          raise MCP::Error.invalid_params("Missing required _meta field #{Protocol::META_CLIENT_CAPABILITIES}", nil, 400)
        end
        level = nil
        if l = meta[Protocol::META_LOG_LEVEL]?
          level = l.as_s?.try { |s| Protocol::LogLevel.parse_level?(s) }
          raise MCP::Error.invalid_params("Invalid log level #{l.to_json}", nil, 400) unless level
        end
        info = meta[Protocol::META_CLIENT_INFO]?
        if (connection = peer.session) && !peer.transport.http?
          # A stdio connection keeps the era of its first request.
          if connection.era.try(&.legacy?)
            raise MCP::Error.invalid_request("This connection was initialized with protocol version " \
                                             "#{connection.protocol_version}; modern requests are not accepted")
          end
          connection.era = Protocol::Era::Modern
        end
        return {Protocol::Era::Modern, version, caps, info, level, nil}
      end

      if (session = peer.session) && session.initialized?
        return {Protocol::Era::Legacy, session.protocol_version, session.client_capabilities,
                session.client_info, nil, session}
      end

      header = peer.header_version
      if header && Protocol.modern?(header)
        raise MCP::Error.invalid_params("Missing required _meta field #{Protocol::META_PROTOCOL_VERSION}", nil, 400)
      end

      if request.method == "ping" || (peer.transport.http? && !peer.stateful?)
        version = header || Protocol::DEFAULT_HEADERLESS_VERSION
        unless Protocol.legacy?(version) && protocol_versions.includes?(version)
          raise MCP::Error.new(ErrorCode::INVALID_REQUEST, "Unsupported protocol version: #{version}", nil, 400)
        end
        return {Protocol::Era::Legacy, version, empty_object, nil, nil, nil}
      end

      raise MCP::Error.invalid_params(
        "Missing required _meta field #{Protocol::META_PROTOCOL_VERSION} " \
        "(clients of protocol versions #{legacy_versions.join(", ")} must send initialize first)", nil, 400)
    end

    private def unsupported_version(requested : String) : MCP::Error
      data = JSON::Any.new({
        "supported" => JSON::Any.new(advertised_versions.map { |v| JSON::Any.new(v) }),
        "requested" => JSON::Any.new(requested),
      })
      MCP::Error.new(ErrorCode::UNSUPPORTED_PROTOCOL_VERSION, "Unsupported protocol version: #{requested}", data, 400)
    end

    # The versions named in `server/discover` and -32022 errors: the modern
    # ones (legacy versions are negotiated by `initialize`), or the legacy
    # ones for a legacy-only server.
    def advertised_versions : Array(String)
      modern = protocol_versions.select { |v| Protocol.modern?(v) }
      modern.empty? ? protocol_versions : modern
    end

    private def legacy_versions : Array(String)
      protocol_versions.select { |v| Protocol.legacy?(v) }
    end

    private def initialize_session(request : JSONRPC::Request, peer : Peer) : Reply
      params = request.params!
      requested = params["protocolVersion"]?.try(&.as_s?)
      raise MCP::Error.invalid_params("initialize requires protocolVersion") unless requested
      versions = legacy_versions
      if versions.empty?
        raise MCP::Error.new(ErrorCode::INVALID_REQUEST,
          "This server does not support initialize; supported protocol versions: #{protocol_versions.join(", ")}",
          nil, 400)
      end
      if (connection = peer.session) && !peer.transport.http?
        if connection.era.try(&.modern?)
          raise unsupported_version(requested)
        end
        if connection.initialized?
          raise MCP::Error.new(ErrorCode::INVALID_REQUEST, "Already initialized")
        end
      end
      version = versions.includes?(requested) ? requested : versions.first
      caps = params["capabilities"]?
      caps = empty_object unless caps && caps.as_h?

      created = nil
      session = if peer.transport.http?
                  peer.stateful? ? (created = sessions.create(peer.principal) || raise MCP::Error.new(ErrorCode::INTERNAL_ERROR, "Session limit reached", nil, 503)) : nil
                else
                  peer.session
                end
      if session
        session.protocol_version = version
        session.client_capabilities = caps
        session.client_info = params["clientInfo"]?
        session.initialized = true
        session.era = Protocol::Era::Legacy
        session.log_level = nil
        unless peer.transport.http?
          session.stream = peer.outbound
          register_connection(session)
        end
      end

      result = {
        "protocolVersion" => JSON::Any.new(version),
        "capabilities"    => JSON::Any.new(capabilities),
        "serverInfo"      => JSON.parse(info.to_json),
      }
      if i = instructions
        result["instructions"] = JSON::Any.new(i)
      end
      Reply.new(JSONRPC.result(request.id, result), 200, created)
    rescue ex : MCP::Error
      Reply.new(JSONRPC.error(request.id, ex), ex.http_status || 200, error_code: ex.code)
    end

    # Adds the era-specific fields every result carries.
    private def finish(result : Hash(String, JSON::Any), ctx : Context) : Hash(String, JSON::Any)
      return result unless ctx.modern?
      result["resultType"] ||= JSON::Any.new("complete")
      meta = result["_meta"]?.try(&.as_h?.try(&.dup)) || {} of String => JSON::Any
      meta[Protocol::META_SERVER_INFO] = JSON.parse(info.to_json)
      result["_meta"] = JSON::Any.new(meta)
      result
    end

    private def dispatch(ctx : Context, peer : Peer) : Hash(String, JSON::Any)
      caps = capabilities
      case ctx.method
      when "server/discover"
        return discover(ctx) if ctx.modern?
      when "subscriptions/listen"
        return listen(ctx) if ctx.modern?
      when "ping"
        return {} of String => JSON::Any if ctx.legacy?
      when "logging/setLevel"
        return set_level(ctx) if ctx.legacy? && caps.has_key?("logging")
      when "resources/subscribe", "resources/unsubscribe"
        return subscribe(ctx) if ctx.legacy? && caps.has_key?("resources")
      when "tools/list"
        return list_tools(ctx) if caps.has_key?("tools")
      when "tools/call"
        return call_tool(ctx) if caps.has_key?("tools")
      when "resources/list"
        return list_resources(ctx) if caps.has_key?("resources")
      when "resources/templates/list"
        return list_templates(ctx) if caps.has_key?("resources")
      when "resources/read"
        return read_resource(ctx) if caps.has_key?("resources")
      when "prompts/list"
        return list_prompts(ctx) if caps.has_key?("prompts")
      when "prompts/get"
        return get_prompt(ctx) if caps.has_key?("prompts")
      when "completion/complete"
        return complete(ctx) if caps.has_key?("completions")
      end
      # A 404 tells modern HTTP clients "unknown method"; legacy clients
      # would read it as "session expired".
      raise MCP::Error.method_not_found(ctx.method, ctx.modern? && peer.transport.http? ? 404 : nil)
    end

    # ---------------------------------------------------------------------
    # Methods
    # ---------------------------------------------------------------------

    private def discover(ctx : Context) : Hash(String, JSON::Any)
      result = {
        "supportedVersions" => JSON::Any.new(advertised_versions.map { |v| JSON::Any.new(v) }),
        "capabilities"      => JSON::Any.new(capabilities),
      }
      if i = instructions
        result["instructions"] = JSON::Any.new(i)
      end
      cacheable(result, ctx)
    end

    private def list_tools(ctx : Context) : Hash(String, JSON::Any)
      page, cursor = paginate(tools, ctx)
      result = {"tools" => JSON.parse(page.to_json)}
      result["nextCursor"] = JSON::Any.new(cursor) if cursor
      cacheable(result, ctx)
    end

    private def call_tool(ctx : Context) : Hash(String, JSON::Any)
      name = string_param!(ctx, "name")
      definition = tool?(name) || raise MCP::Error.invalid_params("Unknown tool: #{name}")
      observe_tool(name, ctx) { run_tool(definition, ctx) }
    end

    private def observe_tool(name : String, ctx : Context, & : -> Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      observers = @observers
      return yield if observers.empty?
      outcome = Observer::Outcome::Error
      started = Time.instant
      begin
        result = yield
        if ctx.cancelled?
          outcome = Observer::Outcome::Cancelled
        elsif result["resultType"]? == "input_required"
          outcome = Observer::Outcome::InputRequired
        elsif result["isError"]? != true
          outcome = Observer::Outcome::Ok
        end
        result
      rescue ex : Cancelled
        outcome = Observer::Outcome::Cancelled
        raise ex
      ensure
        elapsed = Time.instant - started
        observers.each(&.tool_finished(name, elapsed, outcome))
      end
    end

    private def run_tool(definition : ToolDef, ctx : Context) : Hash(String, JSON::Any)
      name = definition.tool.name
      args_any = ctx.params["arguments"]?
      args = if args_any.nil? || args_any.raw.nil?
               {} of String => JSON::Any
             else
               args_any.as_h? || raise MCP::Error.invalid_params("arguments must be an object")
             end
      args = drop_optional_nulls(definition.tool.input_schema, args)
      errors = Schema.validate(definition.tool.input_schema, JSON::Any.new(args))
      unless errors.empty?
        return ToolResult.error("Invalid arguments for tool #{name}: #{errors.join("; ")}").to_h
      end

      with_inputs(ctx) do
        result = begin
          ToolResult.from(definition.handler.call(Arguments.new(args), ctx))
        rescue ex : MCP::Error | Cancelled | InputRequired
          raise ex
        rescue ex
          Log.warn(exception: ex) { "tool #{name} failed" }
          ToolResult.error(ex.message || ex.class.name)
        end
        check_output!(definition, result)
        h = result.to_h
        # Before 2026-07-28 structuredContent had to be an object.
        h.delete("structuredContent") if ctx.legacy? && !h["structuredContent"]?.try(&.as_h?)
        h
      end
    end

    # Models often send `null` for optional parameters; treat it as absent
    # unless the schema allows null or requires the property.
    private def drop_optional_nulls(schema : JSON::Any, args : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      props = schema["properties"]?.try(&.as_h?) || return args
      required = schema["required"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      args.reject do |key, value|
        next false if !value.raw.nil? || required.includes?(key)
        type = props[key]?.try(&.as_h?).try(&.["type"]?)
        allows_null = type.nil? || type == "null" || type.as_a?.try(&.includes?(JSON::Any.new("null")))
        !allows_null
      end
    end

    private def check_output!(definition : ToolDef, result : ToolResult) : Nil
      schema = definition.tool.output_schema || return
      return if result.error?
      structured = result.structured
      unless structured
        raise MCP::Error.internal("Tool #{definition.tool.name} declares an outputSchema but returned no structured content")
      end
      errors = Schema.validate(schema, structured)
      return if errors.empty?
      raise MCP::Error.internal("Tool #{definition.tool.name} returned structured content that violates its outputSchema: #{errors.join("; ")}")
    end

    private def list_resources(ctx : Context) : Hash(String, JSON::Any)
      page, cursor = paginate(resources, ctx)
      result = {"resources" => JSON.parse(page.to_json)}
      result["nextCursor"] = JSON::Any.new(cursor) if cursor
      cacheable(result, ctx)
    end

    private def list_templates(ctx : Context) : Hash(String, JSON::Any)
      page, cursor = paginate(resource_templates, ctx)
      result = {"resourceTemplates" => JSON.parse(page.to_json)}
      result["nextCursor"] = JSON::Any.new(cursor) if cursor
      cacheable(result, ctx)
    end

    private def read_resource(ctx : Context) : Hash(String, JSON::Any)
      uri = string_param!(ctx, "uri")
      with_inputs(ctx) do
        resource = @mutex.synchronize { @resources[uri]? }
        value = nil
        mime = nil
        if resource
          mime = resource.resource.mime_type
          value = resource.handler.call(ctx)
        elsif match = find_template(uri)
          template, vars = match
          mime = template.template.mime_type
          value = template.handler.call(vars, ctx)
        end
        raise resource_not_found(uri, ctx) if value.nil?
        read = ResourceResult.from(value, uri, mime)
        cacheable({"contents" => JSON.parse(read.contents.to_json)}, ctx, read.ttl, read.cache_scope)
      end
    end

    private def find_template(uri : String) : {TemplateDef, Hash(String, String)}?
      @mutex.synchronize { @templates.dup }.each do |template|
        if vars = template.matcher.match(uri)
          return {template, vars}
        end
      end
      nil
    rescue UriTemplate::Unsafe
      # A matching template rejected the value: do not try others.
      nil
    end

    private def resource_not_found(uri : String, ctx : Context) : MCP::Error
      data = JSON::Any.new({"uri" => JSON::Any.new(uri)})
      # 2025-11-25 and earlier used -32002; 2026-07-28 forbids it.
      code = ctx.legacy? ? -32002 : ErrorCode::INVALID_PARAMS
      MCP::Error.new(code, "Resource not found: #{uri}", data)
    end

    private def subscribe(ctx : Context) : Hash(String, JSON::Any)
      uri = string_param!(ctx, "uri")
      if session = ctx.session
        if ctx.method == "resources/subscribe"
          session.subscriptions << uri
        else
          session.subscriptions.delete(uri)
        end
      end
      {} of String => JSON::Any
    end

    private def set_level(ctx : Context) : Hash(String, JSON::Any)
      level_name = string_param!(ctx, "level")
      level = Protocol::LogLevel.parse_level?(level_name) || raise MCP::Error.invalid_params("Invalid log level: #{level_name}")
      ctx.session.try &.log_level = level
      {} of String => JSON::Any
    end

    private def list_prompts(ctx : Context) : Hash(String, JSON::Any)
      page, cursor = paginate(prompts, ctx)
      result = {"prompts" => JSON.parse(page.to_json)}
      result["nextCursor"] = JSON::Any.new(cursor) if cursor
      cacheable(result, ctx)
    end

    private def get_prompt(ctx : Context) : Hash(String, JSON::Any)
      name = string_param!(ctx, "name")
      definition = @mutex.synchronize { @prompts[name]? } || raise MCP::Error.invalid_params("Unknown prompt: #{name}")
      args = string_map(ctx.params["arguments"]?, "arguments")
      definition.prompt.arguments.try &.each do |arg|
        if arg.required && !args.has_key?(arg.name)
          raise MCP::Error.invalid_params("Missing required argument: #{arg.name}")
        end
      end
      with_inputs(ctx) do
        prompt = PromptResult.from(definition.handler.call(args, ctx))
        result = {"messages" => JSON.parse(prompt.messages.to_json)}
        if d = (prompt.description || definition.prompt.description)
          result["description"] = JSON::Any.new(d)
        end
        result
      end
    end

    private def complete(ctx : Context) : Hash(String, JSON::Any)
      ref = ctx.params["ref"]?.try(&.as_h?) || raise MCP::Error.invalid_params("ref must be an object")
      type = ref["type"]?.try(&.as_s?)
      name = case type
             when "ref/prompt"   then ref["name"]?.try(&.as_s?)
             when "ref/resource" then ref["uri"]?.try(&.as_s?)
             end
      raise MCP::Error.invalid_params("Invalid ref") unless type && name
      argument = ctx.params["argument"]?.try(&.as_h?) || raise MCP::Error.invalid_params("argument must be an object")
      arg_name = argument["name"]?.try(&.as_s?) || raise MCP::Error.invalid_params("argument.name must be a string")
      value = argument["value"]?.try(&.as_s?) || raise MCP::Error.invalid_params("argument.value must be a string")
      context_args = string_map(ctx.params["context"]?.try(&.as_h?).try(&.["arguments"]?), "context.arguments")

      if type == "ref/prompt" && @mutex.synchronize { !@prompts.has_key?(name) }
        raise MCP::Error.invalid_params("Unknown prompt: #{name}")
      end
      handler = @mutex.synchronize { @completions[completion_key(type, name, arg_name)]? }
      completion = handler ? CompletionResult.from(handler.call(value, context_args, ctx)) : CompletionResult.new([] of String)
      completion.to_h
    end

    private def listen(ctx : Context) : Hash(String, JSON::Any)
      filter = ctx.params["notifications"]?.try(&.as_h?) || raise MCP::Error.invalid_params("notifications must be an object")
      caps = capabilities
      accepted = {} of String => JSON::Any
      want = ->(key : String, cap : String) do
        if filter[key]?.try(&.as_bool?) && caps.has_key?(cap)
          accepted[key] = JSON::Any.new(true)
          true
        else
          false
        end
      end
      tools = want.call("toolsListChanged", "tools")
      prompts = want.call("promptsListChanged", "prompts")
      resources = want.call("resourcesListChanged", "resources")
      uris = Set(String).new
      if (list = filter["resourceSubscriptions"]?) && caps.has_key?("resources")
        arr = list.as_a? || raise MCP::Error.invalid_params("resourceSubscriptions must be an array")
        arr.each { |u| uris << (u.as_s? || raise MCP::Error.invalid_params("resourceSubscriptions must contain strings")) }
        accepted["resourceSubscriptions"] = JSON::Any.new(uris.map { |u| JSON::Any.new(u) })
      end

      if subscriptions.size >= max_subscriptions
        raise MCP::Error.internal("Subscription limit reached")
      end
      listener = Listener.new(ctx.request_id, ctx.outbound, tools, prompts, resources, uris)
      listener.notify("notifications/subscriptions/acknowledged", {"notifications" => JSON::Any.new(accepted)})
      # Nothing to deliver: end the subscription gracefully right away.
      return {"_meta" => JSON::Any.new({Protocol::META_SUBSCRIPTION_ID => JSON::Any.new(ctx.request_id)})} if accepted.empty?
      subscriptions.add(listener)
      begin
        loop do
          select
          when listener.closing.receive?
            return {"_meta" => JSON::Any.new({Protocol::META_SUBSCRIPTION_ID => JSON::Any.new(ctx.request_id)})}
          when ctx.cancel_token.done.receive?
            raise Cancelled.new
          when timeout(keepalive_interval)
            begin
              ctx.outbound.keepalive
            rescue Closed
              raise Cancelled.new
            end
          end
        end
      ensure
        subscriptions.remove(listener)
      end
    end

    # ---------------------------------------------------------------------
    # Helpers
    # ---------------------------------------------------------------------

    # Runs an MRTR-capable handler: restores earlier rounds from
    # `requestState`/`inputResponses` and converts `InputRequired` into an
    # `InputRequiredResult`.
    private def with_inputs(ctx : Context, & : -> Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      load_inputs(ctx) if ctx.modern?
      yield
    rescue InputRequired
      state = RequestState.new(@secret, request_state_ttl, info.name)
        .encode(ctx.method, ctx.params, ctx.principal, ctx.input_responses, ctx.state)
      {
        "resultType"    => JSON::Any.new("input_required"),
        "inputRequests" => JSON::Any.new(ctx.pending_inputs),
        "requestState"  => JSON::Any.new(state),
      }
    end

    private def load_inputs(ctx : Context) : Nil
      token = ctx.params["requestState"]?
      if token && !token.raw.nil?
        str = token.as_s? || raise MCP::Error.invalid_params("invalid requestState")
        payload = RequestState.new(@secret, request_state_ttl, info.name).decode(str, ctx.method, ctx.params, ctx.principal)
        ctx.input_responses.merge!(payload.responses)
        ctx.state.merge!(payload.state)
      end
      responses = ctx.params["inputResponses"]?
      if responses && !responses.raw.nil?
        h = responses.as_h? || raise MCP::Error.invalid_params("inputResponses must be an object")
        ctx.input_responses.merge!(h)
      end
    end

    private def cacheable(result : Hash(String, JSON::Any), ctx : Context, ttl : Time::Span? = nil,
                          scope : String? = nil) : Hash(String, JSON::Any)
      return result unless ctx.modern?
      result["ttlMs"] = JSON::Any.new((ttl || cache_ttl).total_milliseconds.to_i64.clamp(0_i64, Int64::MAX))
      result["cacheScope"] = JSON::Any.new(scope || cache_scope)
      result
    end

    private def paginate(items : Array(T), ctx : Context) : {Array(T), String?} forall T
      offset = 0
      if cursor = ctx.params["cursor"]?
        offset = decode_cursor(cursor)
        raise MCP::Error.invalid_params("Invalid cursor") if offset > items.size
      end
      size = page_size || items.size
      size = 1 if size < 1
      page = items[offset, size]? || [] of T
      next_offset = offset + size
      {page, next_offset < items.size ? Base64.urlsafe_encode("o:#{next_offset}", padding: false) : nil}
    end

    private def decode_cursor(cursor : JSON::Any) : Int32
      str = cursor.as_s? || raise MCP::Error.invalid_params("Invalid cursor")
      decoded = Base64.decode_string(str)
      raise MCP::Error.invalid_params("Invalid cursor") unless decoded.starts_with?("o:")
      offset = decoded[2..].to_i?(whitespace: false, prefix: false, underscore: false)
      raise MCP::Error.invalid_params("Invalid cursor") unless offset && offset >= 0 && decoded[2..].each_char.all?(&.ascii_number?)
      offset
    rescue Base64::Error
      raise MCP::Error.invalid_params("Invalid cursor")
    end

    private def string_param!(ctx : Context, key : String) : String
      ctx.params[key]?.try(&.as_s?) || raise MCP::Error.invalid_params("#{key} must be a string")
    end

    private def string_map(any : JSON::Any?, name : String) : Hash(String, String)
      result = {} of String => String
      return result if any.nil? || any.raw.nil?
      h = any.as_h? || raise MCP::Error.invalid_params("#{name} must be an object")
      h.each do |k, v|
        result[k] = v.as_s? || raise MCP::Error.invalid_params("#{name}.#{k} must be a string")
      end
      result
    end

    private def completion_key(type : String, name : String, argument : String) : String
      "#{type}\u0000#{name}\u0000#{argument}"
    end

    private def empty_object : JSON::Any
      JSON::Any.new({} of String => JSON::Any)
    end
  end
end
