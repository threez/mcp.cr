# A client for any MCP server:
#
#   crystal run examples/client.cr -- http://127.0.0.1:8080/mcp
#   crystal run examples/client.cr -- ./bin/demo-stdio
require "../src/mcp"

target = ARGV.first? || abort "usage: client <url | command>"
client = target.starts_with?("http") ? MCP::Client.http(target) : MCP::Client.stdio(target, ARGV[1..])
client.on_elicit do |params|
  STDERR.print "#{params["message"]} [y/N] "
  answer = STDIN.gets.try(&.strip.downcase) == "y"
  MCP::Protocol::ElicitResult.accept({"ok" => JSON::Any.new(answer)})
end

client.connect
puts "connected (#{client.era}, #{client.protocol_version}) to #{client.server_info.try(&.["name"])}"
client.list_tools.each { |t| puts "  tool #{t.name}: #{t.description}" }
client.list_resources.each { |r| puts "  resource #{r.uri}" } if client.server_capabilities["resources"]?
client.list_prompts.each { |p| puts "  prompt #{p.name}" } if client.server_capabilities["prompts"]?
client.close
