require "prometheus"
require "../mcp"

# Exports the requests and tool calls of MCP servers as Prometheus metrics.
#
# This file is optional and needs the shard
# [prometheus](https://github.com/threez/prometheus.cr). Add it to the
# `shard.yml` of your application and require this file explicitly:
#
# ```
# require "mcp"
# require "mcp/prometheus"
#
# registry = Prometheus::Registry.new
# registry.register MCP::PrometheusCollector.new(server)
# ```
#
# Every series has the label `server`, by default the name of the server. To
# export several, add them all to the same collector, as a registry accepts
# each metric name once.
#
# - `mcp_server_requests_total`: by `method` and `outcome`, `ok`, `error` or
#   `cancelled`
# - `mcp_server_request_errors_total`: by `method` and JSON-RPC `code`
# - `mcp_server_request_duration_seconds`: by `method`
# - `mcp_server_requests_in_flight`
# - `mcp_server_tool_calls_total`: by `tool` and `outcome`, `ok`, `error`,
#   `cancelled` or `input_required`
# - `mcp_server_tool_duration_seconds`: by `tool`
# - `mcp_server_sessions`: legacy HTTP sessions
# - `mcp_server_subscriptions`: open `subscriptions/listen` streams
#
# A tool that fails answers with a result that says so, which is no JSON-RPC
# error. Such a call has the outcome `error`, but its request is `ok`.
#
# `subscriptions/listen` lasts as long as the client listens. It is counted when
# it ends, but is not part of the duration and of the requests in flight.
#
# Methods the protocol does not know have the `method` `other`, and only
# registered tools become a `tool`, so clients cannot create series.
class MCP::PrometheusCollector
  include ::Prometheus::Collector

  # Upper bounds in seconds, from 1 ms to 5 minutes, as tools can be slow.
  BUCKETS = [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1.0, 5.0, 10.0, 30.0, 60.0, 300.0]

  # Names of all exported metrics.
  NAMES = [
    "mcp_server_requests_total",
    "mcp_server_request_errors_total",
    "mcp_server_request_duration_seconds",
    "mcp_server_requests_in_flight",
    "mcp_server_tool_calls_total",
    "mcp_server_tool_duration_seconds",
    "mcp_server_sessions",
    "mcp_server_subscriptions",
  ]

  @servers = {} of String => Server
  # Scrapes can run on another thread
  @lock = Mutex.new

  # Exports one server.
  def self.new(server : Server, name : String = server.info.name, *, buckets : Array(Float64) = BUCKETS)
    new({name => server}, buckets: buckets)
  end

  # Exports several servers by name.
  def initialize(servers : Hash(String, Server), *, buckets : Array(Float64) = BUCKETS)
    @requests = ::Prometheus::Counter.new("mcp_server_requests_total",
      "Requests that were handled.", ["server", "method", "outcome"])
    @errors = ::Prometheus::Counter.new("mcp_server_request_errors_total",
      "Requests answered with a JSON-RPC error.", ["server", "method", "code"])
    @durations = ::Prometheus::Histogram.new("mcp_server_request_duration_seconds",
      "Time to handle a request.", ["server", "method"], buckets)
    @in_flight = ::Prometheus::Gauge.new("mcp_server_requests_in_flight",
      "Requests that are being handled.", ["server"])
    @tool_calls = ::Prometheus::Counter.new("mcp_server_tool_calls_total",
      "Calls of registered tools.", ["server", "tool", "outcome"])
    @tool_durations = ::Prometheus::Histogram.new("mcp_server_tool_duration_seconds",
      "Time of a tool call.", ["server", "tool"], buckets)
    servers.each { |name, server| add(server, name) }
  end

  # Exports another server. Raises `ArgumentError` if the server or the name is
  # already in use.
  def add(server : Server, name : String = server.info.name) : Nil
    @lock.synchronize do
      if @servers.has_key?(name) || @servers.each_value.any?(&.same?(server))
        raise ArgumentError.new("Server #{name.inspect} is already exported")
      end
      @servers[name] = server
      server.add_observer(Probe.new(name, @requests, @errors, @durations, @in_flight.labels(name), @tool_calls, @tool_durations))
    end
  end

  def family_names : Array(String)
    NAMES.dup
  end

  def collect : Array(::Prometheus::MetricFamily)
    servers = @lock.synchronize { @servers.to_a }
    sessions = ::Prometheus::MetricFamily.new("mcp_server_sessions", "Legacy HTTP sessions.", :gauge)
    subscriptions = ::Prometheus::MetricFamily.new("mcp_server_subscriptions", "Open subscriptions/listen streams.", :gauge)
    servers.each do |name, server|
      sessions.add(sessions.name, server.sessions.size.to_f64, [{"server", name}])
      subscriptions.add(subscriptions.name, server.subscriptions.size.to_f64, [{"server", name}])
    end
    @requests.collect + @errors.collect + @durations.collect + @in_flight.collect +
      @tool_calls.collect + @tool_durations.collect + [sessions, subscriptions]
  end

  # :nodoc:
  # Receives what happens on one server.
  class Probe
    include Server::Observer

    LISTEN = "subscriptions/listen"

    def initialize(@name : String, @requests : ::Prometheus::Counter, @errors : ::Prometheus::Counter,
                   @durations : ::Prometheus::Histogram, @in_flight : ::Prometheus::GaugeChild,
                   @tool_calls : ::Prometheus::Counter, @tool_durations : ::Prometheus::Histogram)
    end

    def request_started(method : String) : Nil
      @in_flight.inc unless method == LISTEN
    end

    def request_finished(method : String, elapsed : Time::Span, outcome : Outcome, error_code : Int32?) : Nil
      method = "other" unless Server::KNOWN_METHODS.includes?(method)
      unless method == LISTEN
        @in_flight.dec
        @durations.labels(@name, method).observe(elapsed.total_seconds)
      end
      @requests.labels(@name, method, outcome.to_s.underscore).inc
      @errors.labels(@name, method, error_code.to_s).inc if error_code
    end

    def tool_finished(tool : String, elapsed : Time::Span, outcome : Outcome) : Nil
      @tool_calls.labels(@name, tool, outcome.to_s.underscore).inc
      @tool_durations.labels(@name, tool).observe(elapsed.total_seconds)
    end
  end
end
