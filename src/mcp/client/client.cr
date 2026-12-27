module MCP
  # An MCP client.
  #
  # ```
  # client = MCP::Client.stdio("my-server", ["--flag"])
  # # or: MCP::Client.http("http://127.0.0.1:8080/mcp", headers: HTTP::Headers{"Authorization" => "Bearer x"})
  #
  # client.on_elicit { |params| MCP::Protocol::ElicitResult.accept({"ok" => JSON::Any.new(true)}) }
  # client.connect # optional; the first request connects
  #
  # client.list_tools.each { |t| puts t.name }
  # result = client.call_tool("echo", {"text" => JSON::Any.new("hi")})
  # puts result.text
  # client.close
  # ```
  #
  # `connect` detects the server's era: it probes with `server/discover`
  # (2026-07-28) and falls back to the `initialize` handshake for legacy
  # servers. Multi round-trip requests are handled transparently by calling
  # the registered `on_elicit` / `on_sample` / `on_roots` handlers.
  class Client
    # A progress update for a request.
    record Progress, progress : Float64, total : Float64?, message : String?

    # The result of `call_tool`.
    struct CallToolResult
      getter content : Array(Protocol::Content)
      getter structured : JSON::Any?
      getter? error : Bool
      getter raw : Hash(String, JSON::Any)

      def initialize(@raw : Hash(String, JSON::Any))
        @content = Client.parse_content(raw["content"]?)
        @structured = raw["structuredContent"]?
        @error = raw["isError"]?.try(&.as_bool?) || false
      end

      # The concatenated text of all text blocks.
      def text : String
        content.compact_map(&.as?(Protocol::TextContent).try(&.text)).join("\n")
      end
    end

    # The result of `get_prompt`.
    struct GetPromptResult
      getter description : String?
      getter messages : Array(Protocol::PromptMessage)

      def initialize(raw : Hash(String, JSON::Any))
        @description = raw["description"]?.try &.as_s?
        @messages = Array(Protocol::PromptMessage).from_json((raw["messages"]? || JSON::Any.new([] of JSON::Any)).to_json)
      end
    end

    # An open `subscriptions/listen` stream (or, against a legacy server,
    # the session's notification stream).
    class Subscription
      getter id : RequestId?
      # What the server agreed to send (modern era).
      getter acknowledged : Hash(String, JSON::Any)? = nil
      @cancel = Channel(Nil).new
      @ack = Channel(Nil).new
      @closed = false

      # :nodoc:
      def initialize(@id : RequestId?)
      end

      # :nodoc:
      def acknowledge(filter : Hash(String, JSON::Any)) : Nil
        return if @acknowledged
        @acknowledged = filter
        @ack.close
      end

      # Waits until the server acknowledged the subscription.
      def wait_acknowledged(timeout : Time::Span = 10.seconds) : Bool
        select
        when @ack.receive?
          true
        when timeout(timeout)
          false
        end
      end

      # Ends the subscription.
      def close : Nil
        return if @closed
        @closed = true
        @cancel.close
      end

      # :nodoc:
      def cancel_channel : Channel(Nil)
        @cancel
      end
    end

    getter transport : Transport
    property client_info : Protocol::Implementation = Protocol::Implementation.new("mcp.cr", MCP::VERSION)
    # Default request timeout.
    property timeout : Time::Span = 60.seconds
    # How long a stdio server may stay silent on the `server/discover` probe
    # before it is treated as a legacy server.
    property probe_timeout : Time::Span = 10.seconds
    # Maximum MRTR rounds per request.
    property max_input_rounds : Int32 = 10
    # Reuse cacheable results (2026-07-28 `ttlMs`) while they are fresh.
    property? cache : Bool = true
    # Upper bound for cache lifetimes, whatever the server says.
    property max_cache_ttl : Time::Span = 24.hours
    # Protocol revisions this client may use, newest first.
    property protocol_versions : Array(String) = Protocol::ALL_VERSIONS.dup

    getter era : Protocol::Era? = nil
    getter protocol_version : String? = nil
    getter server_capabilities : JSON::Any = JSON::Any.new({} of String => JSON::Any)
    getter server_info : JSON::Any? = nil
    getter instructions : String? = nil
    getter supported_versions : Array(String) = [] of String

    @elicit_handler : (Hash(String, JSON::Any) -> Protocol::ElicitResult)? = nil
    @sample_handler : (Hash(String, JSON::Any) -> JSON::Any)? = nil
    @roots_handler : (-> Array(Protocol::Root))? = nil
    @notification_handler : (JSONRPC::Notification ->)? = nil
    @tool_cache = {} of String => Protocol::Tool
    @next_id = Atomic(Int64).new(0)
    @routes = {} of String => (JSONRPC::Notification ->)
    @results = {} of String => {Time::Instant, Hash(String, JSON::Any)}
    @elicitation_waiters = {} of String => Channel(Nil)
    @sampling_tools = false
    @apply_defaults = false
    @completed_elicitations = Set(String).new
    @mutex = Mutex.new
    @connect_mutex = Mutex.new

    def initialize(@transport : Transport)
      @transport.notification_handler = ->(n : JSONRPC::Notification) { route_notification(n) }
      @transport.request_handler = ->(r : JSONRPC::Request) { answer_server_request(r) }
    end

    # Launches a server subprocess and talks stdio to it.
    def self.stdio(command : String, args : Array(String) = [] of String, *,
                   env : Process::Env = nil, chdir : String? = nil) : Client
      new(StdioTransport.spawn(command, args, env: env, chdir: chdir))
    end

    # Talks Streamable HTTP to *url*.
    def self.http(url : String | URI, *, headers : HTTP::Headers = HTTP::Headers.new,
                  tls : HTTP::Client::TLSContext = nil, auth : OAuth::Authorizer? = nil) : Client
      new(HTTPTransport.new(url, headers, tls, auth))
    end

    # Connects to a server in the same process (tests).
    def self.memory(server : Server, principal : String? = nil) : Client
      new(MemoryTransport.new(server, principal))
    end

    # ---------------------------------------------------------------------
    # Handlers
    # ---------------------------------------------------------------------

    # Answers elicitation requests. The block receives the request params
    # (`message`, `mode`, `requestedSchema` or `url`). Declares the
    # `elicitation` capability (form and url).
    #
    # With *apply_defaults* the client declares
    # `elicitation.form.applyDefaults` and fills fields the handler left out
    # of an accepted form with the `default` values of the requested schema.
    def on_elicit(*, apply_defaults : Bool = false, &block : Hash(String, JSON::Any) -> Protocol::ElicitResult) : Nil
      @elicit_handler = block
      @apply_defaults = apply_defaults
    end

    # Answers sampling requests with a `CreateMessageResult`. Declares the
    # `sampling` capability.
    #
    # With *tools* the client also declares `sampling.tools`: requests may
    # then carry `tools`/`toolChoice`, and the handler may answer with
    # `tool_use` content (stopReason `"toolUse"`).
    def on_sample(*, tools : Bool = false, &block : Hash(String, JSON::Any) -> JSON::Any) : Nil
      @sample_handler = block
      @sampling_tools = tools
    end

    # Provides the client's roots. Declares the `roots` capability.
    def on_roots(&block : -> Array(Protocol::Root)) : Nil
      @roots_handler = block
    end

    # Receives notifications that are not tied to a request (legacy list
    # changes, log messages without a request stream, ...).
    def on_notification(&block : JSONRPC::Notification ->) : Nil
      @notification_handler = block
    end

    # The capabilities declared to the server.
    def capabilities : Hash(String, JSON::Any)
      caps = {} of String => JSON::Any
      empty = JSON::Any.new({} of String => JSON::Any)
      if @elicit_handler
        form = @apply_defaults ? JSON::Any.new({"applyDefaults" => JSON::Any.new(true)}) : empty
        caps["elicitation"] = JSON::Any.new({"form" => form, "url" => empty})
      end
      if @sample_handler
        caps["sampling"] = @sampling_tools ? JSON::Any.new({"tools" => empty}) : empty
      end
      caps["roots"] = empty if @roots_handler
      caps
    end

    # ---------------------------------------------------------------------
    # Connection
    # ---------------------------------------------------------------------

    # Determines the protocol era (and for legacy servers performs the
    # `initialize` handshake). Called implicitly by the first request.
    def connect(era : Protocol::Era? = nil) : self
      @connect_mutex.synchronize do
        return self if @era
        case era
        when Protocol::Era::Modern then connect_modern
        when Protocol::Era::Legacy then connect_legacy
        else                            negotiate
        end
      end
      self
    end

    def connected? : Bool
      !@era.nil?
    end

    def close : Nil
      @transport.close
    end

    private def negotiate : Nil
      modern = protocol_versions.select { |v| Protocol.modern?(v) }
      if modern.empty?
        connect_legacy
        return
      end
      begin
        connect_modern(probe: true)
      rescue ex : MCP::Error
        raise ex if {ErrorCode::HEADER_MISMATCH, ErrorCode::MISSING_REQUIRED_CLIENT_CAPABILITY}.includes?(ex.code)
        if ex.code == ErrorCode::UNSUPPORTED_PROTOCOL_VERSION && (supported = supported_list(ex.data))
          if version = protocol_versions.find { |v| Protocol.modern?(v) && supported.includes?(v) }
            # Retry once with a common version; a second -32022 propagates.
            connect_modern(version)
            return
          end
          # A modern server whose versions we do not speak: no fallback.
          raise ex if supported.any? { |v| Protocol.modern_era?(v) } && supported.none? { |v| Protocol.legacy?(v) }
        end
        raise ex unless legacy_allowed?
        connect_legacy
      rescue ex : TransportError
        # Only 400/404/405 without a modern error body identify a legacy
        # server; network failures and other statuses (5xx, ...) tell nothing,
        # so they are no reason to downgrade.
        raise ex if @transport.http? && !ex.status.in?(400, 404, 405)
        raise ex unless legacy_allowed?
        Log.debug { "modern probe failed (#{ex.message}), falling back to initialize" }
        connect_legacy
      rescue ex : TimeoutError
        # A silent stdio server is a legacy one; over HTTP a timeout is not
        # an era signal.
        raise ex if @transport.http? || !legacy_allowed?
        connect_legacy
      end
    end

    private def legacy_allowed? : Bool
      protocol_versions.any? { |v| Protocol.legacy?(v) }
    end

    private def supported_list(data : JSON::Any?) : Array(String)?
      list = data.try(&.as_h?).try(&.["supported"]?).try(&.as_a?) || return
      versions = list.compact_map(&.as_s?)
      versions.size == list.size ? versions : nil
    end

    private def connect_modern(version : String = protocol_versions.find { |v| Protocol.modern?(v) } || Protocol::LATEST,
                               probe : Bool = false) : Nil
      timeout = probe && !@transport.http? ? {@timeout, probe_timeout}.min : @timeout
      response = send_request("server/discover", {} of String => JSON::Any, version, Protocol::Era::Modern, timeout)
      result = response.result!
      supported = result["supportedVersions"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      unless supported.includes?(version)
        if alt = protocol_versions.find { |v| Protocol.modern?(v) && supported.includes?(v) }
          version = alt
        else
          raise MCP::Error.new(ErrorCode::UNSUPPORTED_PROTOCOL_VERSION, "No common modern protocol version",
            JSON::Any.new({"supported" => JSON::Any.new(supported.map { |v| JSON::Any.new(v) }),
                           "requested" => JSON::Any.new(version)}))
        end
      end
      @supported_versions = supported
      @server_capabilities = result["capabilities"]? || JSON::Any.new({} of String => JSON::Any)
      @server_info = result["_meta"]?.try(&.[Protocol::META_SERVER_INFO]?)
      @instructions = result["instructions"]?.try &.as_s?
      @protocol_version = version
      @transport.modern = true
      @era = Protocol::Era::Modern
    end

    private def connect_legacy : Nil
      legacy = protocol_versions.select { |v| Protocol.legacy?(v) }
      raise ClientError.new("server does not speak a modern protocol version and legacy versions are disabled") if legacy.empty?
      params = {
        "protocolVersion" => JSON::Any.new(legacy.first),
        "capabilities"    => JSON::Any.new(legacy_capabilities),
        "clientInfo"      => JSON.parse(client_info.to_json),
      }
      response = send_request("initialize", params, nil, Protocol::Era::Legacy, @timeout)
      result = response.result!
      version = result["protocolVersion"]?.try(&.as_s?) || raise ClientError.new("initialize result has no protocolVersion")
      unless legacy.includes?(version)
        raise ClientError.new("server negotiated unsupported protocol version #{version}")
      end
      @protocol_version = version
      @supported_versions = [version]
      @server_capabilities = result["capabilities"]? || JSON::Any.new({} of String => JSON::Any)
      @server_info = result["serverInfo"]?
      @instructions = result["instructions"]?.try &.as_s?
      @era = Protocol::Era::Legacy
      @transport.notify(JSONRPC::Notification.new("notifications/initialized"), HTTP::Headers{"MCP-Protocol-Version" => version})
      @transport.legacy_initialized(version)
    end

    private def legacy_capabilities : Hash(String, JSON::Any)
      caps = capabilities
      if caps.has_key?("roots")
        caps["roots"] = JSON::Any.new({"listChanged" => JSON::Any.new(false)})
      end
      caps
    end

    # ---------------------------------------------------------------------
    # API
    # ---------------------------------------------------------------------

    # Sends a request and returns its (complete) result, answering input
    # requests (MRTR) on the way. *progress* receives progress updates.
    def request(method : String, params : Hash(String, JSON::Any) = {} of String => JSON::Any, *,
                progress : (Progress ->)? = nil, timeout : Time::Span = @timeout,
                cancel : Channel(Nil)? = nil, on_notification : (JSONRPC::Notification ->)? = nil) : Hash(String, JSON::Any)
      connect
      reinitialized = false
      url_rounds = 0
      loop do
        return request_once(method, params, progress, timeout, cancel, on_notification)
      rescue ex : SessionExpired
        # The legacy session expired: start a new one and retry once.
        raise ex if reinitialized
        reinitialized = true
        reconnect_legacy
      rescue ex : MCP::Error
        # 2025-11-25: complete the URL elicitations, then retry.
        raise ex unless ex.code == ErrorCode::URL_ELICITATION_REQUIRED && current_era.legacy?
        url_rounds += 1
        raise ex if url_rounds > max_input_rounds
        complete_url_elicitations(ex, timeout)
      end
    end

    # Shows each required URL elicitation to the user (`on_elicit`) and waits
    # for `notifications/elicitation/complete` for all of them.
    private def complete_url_elicitations(error : MCP::Error, timeout : Time::Span) : Nil
      handler = @elicit_handler || raise error
      list = error.data.try(&.["elicitations"]?).try(&.as_a?) || raise error
      ids = [] of String
      list.each do |item|
        params = item.as_h? || raise error
        id = params["elicitationId"]?.try(&.as_s?) || raise error
        answer = handler.call(params)
        raise error unless answer.accepted?
        ids << id
      end
      deadline = Time.instant + timeout
      ids.each do |id|
        channel = @mutex.synchronize do
          @completed_elicitations.delete(id) ? nil : (@elicitation_waiters[id] ||= Channel(Nil).new)
        end
        next unless channel
        select
        when channel.receive?
        when timeout({deadline - Time.instant, Time::Span.zero}.max)
          @mutex.synchronize { @elicitation_waiters.delete(id) }
          raise TimeoutError.new("URL elicitation #{id} was not completed in time")
        end
      end
    end

    CACHEABLE = {"server/discover", "tools/list", "prompts/list", "resources/list", "resources/templates/list", "resources/read"}

    # Drops cached results.
    def clear_cache : Nil
      @mutex.synchronize { @results.clear }
    end

    # Evicts cached results and tool schemas a change notification affects.
    private def evict_for(notification : JSONRPC::Notification) : Nil
      prefixes = case notification.method
                 when "notifications/tools/list_changed"     then ["tools/list"]
                 when "notifications/prompts/list_changed"   then ["prompts/list"]
                 when "notifications/resources/list_changed" then ["resources/list", "resources/templates/list"]
                 when "notifications/resources/updated"
                   uri = notification.params!["uri"]?.try(&.as_s?)
                   uri ? [cache_key("resources/read", {"uri" => JSON::Any.new(uri)})] : [] of String
                 else [] of String
                 end
      return if prefixes.empty?
      @mutex.synchronize do
        @tool_cache.clear if notification.method == "notifications/tools/list_changed"
        @results.reject! { |key, _| prefixes.any? { |p| key == p || key.starts_with?(p + "\u0000") } }
      end
    end

    private def cache_key(method : String, params : Hash(String, JSON::Any)) : String
      relevant = params.reject { |k, _| k == "_meta" }
      "#{method}\u0000#{Schema.canonical_json(JSON::Any.new(relevant))}"
    end

    private def cached(method : String, params : Hash(String, JSON::Any)) : Hash(String, JSON::Any)?
      return unless cache? && CACHEABLE.includes?(method)
      key = cache_key(method, params)
      @mutex.synchronize do
        entry = @results[key]? || return
        if Time.instant >= entry[0]
          @results.delete(key)
          return
        end
        entry[1].dup
      end
    end

    private def remember(method : String, params : Hash(String, JSON::Any), result : Hash(String, JSON::Any)) : Nil
      return unless cache? && CACHEABLE.includes?(method)
      return if params.has_key?("inputResponses") || params.has_key?("requestState")
      ttl = result["ttlMs"]?.try { |t| t.as_i64? || t.as_f?.try(&.clamp(0.0, 1e15).to_i64) } || return
      return unless ttl > 0
      lifetime = {ttl.milliseconds, max_cache_ttl}.min
      @mutex.synchronize { @results[cache_key(method, params)] = {Time.instant + lifetime, result.dup} }
    end

    private def request_once(method : String, params : Hash(String, JSON::Any), progress : (Progress ->)?,
                             timeout : Time::Span, cancel : Channel(Nil)?,
                             on_notification : (JSONRPC::Notification ->)?) : Hash(String, JSON::Any)
      era = current_era
      if era.modern? && (hit = cached(method, params))
        return hit
      end
      # The timeout covers the whole multi round-trip flow.
      deadline = Time.instant + timeout
      current = params.dup
      rounds = 0
      loop do
        remaining = deadline - Time.instant
        raise TimeoutError.new("#{method} timed out after #{timeout}") if remaining <= Time::Span.zero
        response = send_request(method, current, @protocol_version, era, remaining, progress, cancel, on_notification)
        result = response.result!
        if era.modern? && result["resultType"]?.try(&.as_s?) == "input_required"
          rounds += 1
          raise ClientError.new("#{method}: server asked for input more than #{max_input_rounds} times") if rounds > max_input_rounds
          requests = result["inputRequests"]?.try(&.as_h?) || {} of String => JSON::Any
          state = result["requestState"]?
          if requests.empty? && state.nil?
            raise ClientError.new("#{method}: input_required result without inputRequests or requestState")
          end
          current = params.dup
          current["inputResponses"] = JSON::Any.new(fulfil(requests)) unless requests.empty?
          current["requestState"] = state if state
          # A round with only state: back off a little before retrying.
          sleep (50 * rounds).milliseconds if requests.empty?
          next
        end
        if era.legacy?
          # 2026 vocabulary never leaks out of a legacy result.
          {"resultType", "ttlMs", "cacheScope"}.each { |k| result.delete(k) }
        end
        remember(method, params, result) if era.modern?
        return result
      end
    end

    private def reconnect_legacy : Nil
      @connect_mutex.synchronize do
        @transport.as?(HTTPTransport).try &.reset_session
        @era = nil
        connect_legacy
      end
    end

    # Pings the server (legacy `ping`; `server/discover` for modern servers).
    def ping : Nil
      connect
      request(current_era.modern? ? "server/discover" : "ping")
    end

    # Fetches the server's discovery document (modern servers).
    def discover : Hash(String, JSON::Any)
      request("server/discover")
    end

    # All tools (follows pagination). Over HTTP, tools with invalid
    # `x-mcp-header` annotations are dropped, as the spec requires.
    def list_tools : Array(Protocol::Tool)
      tools = paginate("tools/list", "tools") { |any| Protocol::Tool.from_json(any.to_json) }
      if @transport.http?
        tools = tools.select do |tool|
          if err = Schema.header_error(tool.input_schema)
            Log.warn { "ignoring tool #{tool.name}: #{err}" }
            false
          else
            true
          end
        end
      end
      @mutex.synchronize do
        @tool_cache.clear
        tools.each { |t| @tool_cache[t.name] = t }
      end
      tools
    end

    # Calls a tool.
    def call_tool(name : String, arguments : Hash(String, JSON::Any) = {} of String => JSON::Any, *,
                  progress : (Progress ->)? = nil, timeout : Time::Span = @timeout) : CallToolResult
      connect
      # Over modern HTTP the tool schema decides which Mcp-Param headers to
      # send, so the tool list is needed first.
      modern_http = @transport.http? && current_era.modern?
      if modern_http && @mutex.synchronize { @tool_cache.empty? }
        list_tools rescue nil
      end
      params = {"name" => JSON::Any.new(name), "arguments" => JSON::Any.new(arguments)}
      raw = begin
        request("tools/call", params, progress: progress, timeout: timeout)
      rescue ex : MCP::Error
        raise ex unless modern_http && ex.code == ErrorCode::HEADER_MISMATCH
        # The tool schema may have changed: re-list once and retry once.
        @mutex.synchronize { @tool_cache.clear }
        list_tools
        request("tools/call", params, progress: progress, timeout: timeout)
      end
      result = CallToolResult.new(raw)
      check_output(name, result)
      result
    end

    # :ditto:
    def call_tool(name : String, arguments : NamedTuple | Hash, **opts) : CallToolResult
      call_tool(name, JSON.parse(arguments.to_json).as_h, **opts)
    end

    def list_resources : Array(Protocol::Resource)
      paginate("resources/list", "resources") { |any| Protocol::Resource.from_json(any.to_json) }
    end

    def list_resource_templates : Array(Protocol::ResourceTemplate)
      paginate("resources/templates/list", "resourceTemplates") { |any| Protocol::ResourceTemplate.from_json(any.to_json) }
    end

    def read_resource(uri : String) : Array(Protocol::ResourceContents)
      result = request("resources/read", {"uri" => JSON::Any.new(uri)})
      Array(Protocol::ResourceContents).from_json((result["contents"]? || JSON::Any.new([] of JSON::Any)).to_json)
    end

    def list_prompts : Array(Protocol::Prompt)
      paginate("prompts/list", "prompts") { |any| Protocol::Prompt.from_json(any.to_json) }
    end

    def get_prompt(name : String, arguments : Hash(String, String) = {} of String => String) : GetPromptResult
      params = {"name" => JSON::Any.new(name), "arguments" => JSON.parse(arguments.to_json)}
      GetPromptResult.new(request("prompts/get", params))
    end

    # Completes an argument of a prompt (`ref_type: "ref/prompt"`, *name* =
    # prompt name) or a resource template (`"ref/resource"`, *name* = URI
    # template).
    def complete(ref_type : String, name : String, argument : String, value : String,
                 context : Hash(String, String) = {} of String => String) : CompletionResult
      ref = {"type" => JSON::Any.new(ref_type)}
      ref[ref_type == "ref/resource" ? "uri" : "name"] = JSON::Any.new(name)
      params = {
        "ref"      => JSON::Any.new(ref),
        "argument" => JSON::Any.new({"name" => JSON::Any.new(argument), "value" => JSON::Any.new(value)}),
      }
      params["context"] = JSON::Any.new({"arguments" => JSON.parse(context.to_json)}) unless context.empty?
      result = request("completion/complete", params)
      c = result["completion"]?.try(&.as_h?) || {} of String => JSON::Any
      values = c["values"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      CompletionResult.new(values, c["total"]?.try(&.as_i64?).try(&.clamp(0, Int32::MAX).to_i32), c["hasMore"]?.try(&.as_bool?))
    end

    # Sets the server log level (legacy servers; modern servers take the
    # level per request).
    def log_level=(level : Protocol::LogLevel) : Nil
      request("logging/setLevel", {"level" => JSON::Any.new(level.wire)})
    end

    # Listens for change notifications. Against a modern server this opens
    # a `subscriptions/listen` stream; against a legacy server it subscribes
    # to the resources and relays the session's notifications. The block
    # receives every notification of the subscription.
    def listen(*, tools : Bool = false, prompts : Bool = false, resources : Bool = false,
               uris : Array(String) = [] of String, &handler : JSONRPC::Notification ->) : Subscription
      connect
      if current_era.legacy?
        uris.each { |uri| request("resources/subscribe", {"uri" => JSON::Any.new(uri)}) }
        subscription = Subscription.new(nil)
        previous = @notification_handler
        @notification_handler = ->(n : JSONRPC::Notification) do
          handler.call(n) unless subscription.cancel_channel.closed?
          previous.try &.call(n)
        end
        subscription.acknowledge({} of String => JSON::Any)
        return subscription
      end

      filter = {} of String => JSON::Any
      filter["toolsListChanged"] = JSON::Any.new(true) if tools
      filter["promptsListChanged"] = JSON::Any.new(true) if prompts
      filter["resourcesListChanged"] = JSON::Any.new(true) if resources
      filter["resourceSubscriptions"] = JSON::Any.new(uris.map { |u| JSON::Any.new(u) }) unless uris.empty?

      id = next_id
      subscription = Subscription.new(id)
      on_message = ->(n : JSONRPC::Notification) do
        evict_for(n)
        if n.method == "notifications/subscriptions/acknowledged"
          subscription.acknowledge(n.params!["notifications"]?.try(&.as_h?) || {} of String => JSON::Any)
        else
          handler.call(n)
        end
      end
      @mutex.synchronize { @routes["sub:#{id}"] = on_message }
      spawn do
        send_request("subscriptions/listen", {"notifications" => JSON::Any.new(filter)}, @protocol_version,
          Protocol::Era::Modern, 3650.days, nil, subscription.cancel_channel, on_message, id)
      rescue Cancelled
      rescue ex
        Log.debug { "subscription ended: #{ex.message}" }
      ensure
        @mutex.synchronize { @routes.delete("sub:#{id}") }
      end
      subscription
    end

    # ---------------------------------------------------------------------
    # Internals
    # ---------------------------------------------------------------------

    private def paginate(method : String, key : String, & : JSON::Any -> T) : Array(T) forall T
      items = [] of T
      cursor = nil
      seen = Set(String).new
      loop do
        params = {} of String => JSON::Any
        params["cursor"] = JSON::Any.new(cursor) if cursor
        result = request(method, params)
        result[key]?.try(&.as_a?).try &.each { |any| items << yield any }
        cursor = result["nextCursor"]?.try(&.as_s?)
        break unless cursor
        raise ClientError.new("#{method}: server repeated cursor #{cursor}") unless seen.add?(cursor)
      end
      items
    end

    private def send_request(method : String, params : Hash(String, JSON::Any), version : String?,
                             era : Protocol::Era, timeout : Time::Span, progress : (Progress ->)? = nil,
                             cancel : Channel(Nil)? = nil, on_notification : (JSONRPC::Notification ->)? = nil,
                             id : RequestId? = nil) : JSONRPC::Response
      id ||= next_id
      p = params.dup
      meta = p["_meta"]?.try(&.as_h?.try(&.dup)) || {} of String => JSON::Any
      token = nil
      if progress
        token = "p-#{id}"
        meta[Protocol::META_PROGRESS_TOKEN] = JSON::Any.new(token)
      end
      if era.modern?
        meta[Protocol::META_PROTOCOL_VERSION] = JSON::Any.new(version || Protocol::LATEST)
        meta[Protocol::META_CLIENT_CAPABILITIES] = JSON::Any.new(capabilities)
        meta[Protocol::META_CLIENT_INFO] = JSON.parse(client_info.to_json)
      end
      p["_meta"] = JSON::Any.new(meta) unless meta.empty?

      stream_handler = ->(n : JSONRPC::Notification) do
        if on_notification && n.method != "notifications/progress"
          on_notification.call(n)
        else
          route_notification(n)
        end
      end
      if progress && token
        @mutex.synchronize do
          @routes["progress:#{token}"] = ->(n : JSONRPC::Notification) do
            params = n.params!
            value = params["progress"]?.try { |v| v.as_f? || v.as_i64?.try(&.to_f64) }
            if value
              total = params["total"]?.try { |v| v.as_f? || v.as_i64?.try(&.to_f64) }
              progress.call(Progress.new(value, total, params["message"]?.try(&.as_s?)))
            end
            nil
          end
        end
      end

      headers = era.modern? ? modern_headers(method, p, version || Protocol::LATEST) : legacy_headers(method)
      begin
        @transport.request(JSONRPC::Request.new(id, method, p), headers, timeout, cancel, stream_handler)
      ensure
        @mutex.synchronize { @routes.delete("progress:#{token}") } if token
      end
    end

    private def modern_headers(method : String, params : Hash(String, JSON::Any), version : String) : HTTP::Headers
      h = HTTP::Headers.new
      return h unless @transport.http?
      h["MCP-Protocol-Version"] = version
      h["Mcp-Method"] = method
      if field = HTTPHandler::NAME_METHODS[method]?
        if value = params[field]?.try(&.as_s?)
          h["Mcp-Name"] = HeaderValue.encode(value)
        end
      end
      if method == "tools/call" && (name = params["name"]?.try(&.as_s?))
        if tool = @mutex.synchronize { @tool_cache[name]? }
          args = params["arguments"]?
          (Schema.header_paths(tool.input_schema) rescue [] of Schema::HeaderParam).each do |param|
            value = param.path.reduce(args) { |acc, key| acc.try(&.as_h?).try(&.[key]?) }
            next if value.nil? || value.raw.nil?
            if encoded = HeaderValue.encode(value)
              h["Mcp-Param-#{param.name}"] = encoded
            end
          end
        end
      end
      h
    end

    private def legacy_headers(method : String) : HTTP::Headers
      HTTP::Headers.new
    end

    private def fulfil(requests : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      responses = {} of String => JSON::Any
      requests.each do |key, request|
        method = request["method"]?.try(&.as_s?) || raise ClientError.new("invalid input request #{key}")
        params = request["params"]?.try(&.as_h?) || {} of String => JSON::Any
        responses[key] = input_response(method, params)
      end
      responses
    end

    private def input_response(method : String, params : Hash(String, JSON::Any)) : JSON::Any
      case method
      when "elicitation/create"
        handler = @elicit_handler || raise ClientError.new("server requested elicitation but no on_elicit handler is set")
        result = handler.call(params)
        result = Client.apply_defaults(result, params["requestedSchema"]?) if @apply_defaults
        JSON.parse(result.to_json)
      when "sampling/createMessage"
        handler = @sample_handler || raise ClientError.new("server requested sampling but no on_sample handler is set")
        if (params.has_key?("tools") || params.has_key?("toolChoice")) && !@sampling_tools
          raise ClientError.new("server requested sampling with tools, which this client did not declare")
        end
        handler.call(params)
      when "roots/list"
        handler = @roots_handler || raise ClientError.new("server requested roots but no on_roots handler is set")
        JSON::Any.new({"roots" => JSON.parse(handler.call.to_json)})
      else
        raise ClientError.new("unsupported input request #{method}")
      end
    end

    # Legacy server-to-client requests.
    private def answer_server_request(request : JSONRPC::Request) : JSONRPC::Response
      result = case request.method
               when "ping" then JSON::Any.new({} of String => JSON::Any)
               when "elicitation/create", "sampling/createMessage", "roots/list"
                 return method_not_found(request) unless serves?(request.method)
                 input_response(request.method, request.params!)
               else
                 return method_not_found(request)
               end
      JSONRPC::Response.new(request.id, result)
    rescue ex : ClientError
      JSONRPC::Response.new(request.id, nil, JSONRPC::ErrorObject.new(ErrorCode::INVALID_PARAMS, ex.message || "error"))
    rescue ex : MCP::Error
      JSONRPC::Response.new(request.id, nil, JSONRPC::ErrorObject.new(ex.code, ex.message || "error", ex.data))
    rescue ex
      JSONRPC::Response.new(request.id, nil, JSONRPC::ErrorObject.new(ErrorCode::INTERNAL_ERROR, ex.message || "error"))
    end

    # Whether this client handles a server request: a handler is registered
    # and the negotiated protocol version defines the method.
    private def serves?(method : String) : Bool
      version = @protocol_version || return false
      case method
      when "elicitation/create"
        !@elicit_handler.nil? && Protocol.at_least?(version, "2025-06-18")
      when "sampling/createMessage" then !@sample_handler.nil?
      when "roots/list"             then !@roots_handler.nil?
      else                               false
      end
    end

    private def method_not_found(request : JSONRPC::Request) : JSONRPC::Response
      JSONRPC::Response.new(request.id, nil,
        JSONRPC::ErrorObject.new(ErrorCode::METHOD_NOT_FOUND, "Method not found: #{request.method}"))
    end

    # Validates structured tool output against the cached `outputSchema`
    # (clients SHOULD do this). Results with `isError` are not checked.
    private def check_output(name : String, result : CallToolResult) : Nil
      return if result.error?
      schema = @mutex.synchronize { @tool_cache[name]? }.try(&.output_schema) || return
      structured = result.structured
      unless structured
        raise ClientError.new("tool #{name} declares an outputSchema but returned no structuredContent")
      end
      errors = Schema.validate(schema, structured)
      return if errors.empty?
      raise ClientError.new("tool #{name} returned structuredContent that violates its outputSchema: #{errors.join("; ")}")
    end

    private def route_notification(notification : JSONRPC::Notification) : Nil
      params = notification.params!
      if notification.method == "notifications/elicitation/complete" && (id = params["elicitationId"]?.try(&.as_s?))
        @mutex.synchronize do
          if waiter = @elicitation_waiters.delete(id)
            waiter.close
          else
            @completed_elicitations << id
          end
        end
      end
      evict_for(notification)
      route = nil
      if notification.method == "notifications/progress" && (token = params["progressToken"]?)
        route = @mutex.synchronize { @routes["progress:#{token.raw}"]? }
      elsif sub = params["_meta"]?.try(&.as_h?).try(&.[Protocol::META_SUBSCRIPTION_ID]?)
        route = @mutex.synchronize { @routes["sub:#{sub.raw}"]? }
      end
      if route
        route.call(notification)
      else
        @notification_handler.try &.call(notification)
      end
    rescue ex
      Log.warn(exception: ex) { "notification handler failed" }
    end

    private def current_era : Protocol::Era
      @era || raise ClientError.new("not connected")
    end

    private def next_id : Int64
      @next_id.add(1) + 1
    end

    # Fills fields missing from an accepted form with the schema defaults.
    def self.apply_defaults(result : Protocol::ElicitResult, schema : JSON::Any?) : Protocol::ElicitResult
      return result unless result.accepted?
      properties = schema.try(&.["properties"]?).try(&.as_h?) || return result
      content = result.content.try(&.dup) || {} of String => JSON::Any
      properties.each do |name, property|
        next if content.has_key?(name)
        if default = property.as_h?.try(&.["default"]?)
          content[name] = default
        end
      end
      Protocol::ElicitResult.accept(content)
    end

    # :nodoc:
    def self.parse_content(any : JSON::Any?) : Array(Protocol::Content)
      blocks = [] of Protocol::Content
      any.try(&.as_a?).try &.each do |block|
        blocks << Protocol::Content.from_json(block.to_json)
      rescue JSON::Error
        Log.debug { "skipping unknown content block #{block["type"]?}" }
      end
      blocks
    end
  end
end
