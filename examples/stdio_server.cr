# A stdio MCP server. Try it with Claude Code:
#
#   crystal build examples/stdio_server.cr -o bin/demo-stdio
#   claude mcp add mcp-cr-demo -- $PWD/bin/demo-stdio
require "../src/mcp"

server = MCP::Server.build(name: "mcp-cr-demo", version: MCP::VERSION) do
  instructions "A demo server for mcp.cr"

  tool "echo" do
    description "Echoes the given text"
    annotations read_only: true
    input { string :text, required: true, description: "Text to echo" }
    call { |args, _ctx| args.string("text") }
  end

  tool "noisy" do
    description "Prints to stdout (which must not corrupt the protocol)"
    call do |_args, _ctx|
      puts "this goes to stderr, not into the protocol stream"
      "still fine"
    end
  end

  tool "countdown" do
    description "Counts down, reporting progress"
    input { integer :from, minimum: 1, maximum: 10, default: 3 }
    call do |args, ctx|
      from = args.int?("from") || 3
      from.downto(1) do |i|
        ctx.check_cancelled!
        ctx.progress(from - i + 1, total: from, message: "#{i}...")
        sleep 100.milliseconds
      end
      "liftoff"
    end
  end

  tool "confirm_delete" do
    description "Asks the user before deleting a (pretend) file"
    annotations destructive: true
    input { string :path, required: true }
    call do |args, ctx|
      answer = ctx.elicit(:confirm, "Delete #{args.string("path")}?") { boolean :ok, required: true, title: "Delete" }
      next MCP.error_result("not deleted") unless answer.accepted? && answer["ok"].as_bool
      "deleted #{args.string("path")}"
    end
  end

  resource "demo://time", name: "time", mime_type: "text/plain" do |_ctx|
    Time.utc.to_rfc3339
  end

  prompt "summarize" do
    description "Summarize a text"
    argument :text, required: true
    get { |args, _ctx| "Please summarize:\n\n#{args["text"]}" }
  end
end

server.run_stdio
