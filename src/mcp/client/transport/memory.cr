module MCP
  class Client
    # Connects a client to a server in the same process through pipes, using
    # the real stdio transports on both ends. Meant for tests:
    #
    # ```
    # client = MCP::Client.new(MCP::Client::MemoryTransport.new(server))
    # client.call_tool("echo", {"text" => "hi"})
    # ```
    class MemoryTransport < StdioTransport
      getter server : Server

      def initialize(server : Server, principal : String? = nil)
        @server = server
        client_reader, server_writer = IO.pipe
        server_reader, client_writer = IO.pipe
        ::spawn do
          MCP::StdioTransport.new(server, server_reader, server_writer, principal).run
        ensure
          server_writer.close rescue nil
        end
        super(client_reader, client_writer)
      end
    end
  end
end
