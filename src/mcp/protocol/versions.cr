module MCP
  # Protocol revision constants and helpers.
  module Protocol
    # The current revision.
    LATEST = "2026-07-28"
    # The newest revision that uses the `initialize` handshake.
    LATEST_LEGACY = "2025-11-25"

    # Revisions with per-request `_meta` (no handshake).
    MODERN_VERSIONS = [LATEST]
    # Revisions with the `initialize` handshake, newest first.
    LEGACY_VERSIONS = [LATEST_LEGACY, "2025-06-18", "2025-03-26"]
    # Every supported revision, newest first.
    ALL_VERSIONS = MODERN_VERSIONS + LEGACY_VERSIONS

    # The version assumed for HTTP requests without `MCP-Protocol-Version`
    # (clients older than 2025-06-18 did not send the header).
    DEFAULT_HEADERLESS_VERSION = "2025-03-26"

    META_PROTOCOL_VERSION    = "io.modelcontextprotocol/protocolVersion"
    META_CLIENT_INFO         = "io.modelcontextprotocol/clientInfo"
    META_CLIENT_CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
    META_LOG_LEVEL           = "io.modelcontextprotocol/logLevel"
    META_SERVER_INFO         = "io.modelcontextprotocol/serverInfo"
    META_SUBSCRIPTION_ID     = "io.modelcontextprotocol/subscriptionId"
    META_PROGRESS_TOKEN      = "progressToken"

    # The two protocol eras.
    enum Era
      Modern
      Legacy
    end

    def self.modern?(version : String) : Bool
      MODERN_VERSIONS.includes?(version)
    end

    # Whether *version* belongs to the modern era (2026-07-28 or later),
    # including future revisions this library does not know.
    def self.modern_era?(version : String) : Bool
      version >= LATEST
    end

    def self.legacy?(version : String) : Bool
      LEGACY_VERSIONS.includes?(version)
    end

    def self.supported?(version : String) : Bool
      ALL_VERSIONS.includes?(version)
    end

    # Whether *version* is at least *other* (versions are ISO dates).
    def self.at_least?(version : String, other : String) : Bool
      version >= other
    end

    # Syslog severities (RFC 5424) used by `notifications/message`.
    enum LogLevel
      Debug
      Info
      Notice
      Warning
      Error
      Critical
      Alert
      Emergency

      def self.parse_level?(value : String) : LogLevel?
        {% begin %}
          case value
          {% for c in @type.constants %}
          when {{ c.stringify.downcase }} then {{ c }}
          {% end %}
          end
        {% end %}
      end

      def wire : String
        to_s.downcase
      end
    end
  end
end
