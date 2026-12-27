module MCP
  # Matches URIs against the RFC 6570 templates of resource templates.
  #
  # Supported expressions: `{var}` (one path segment, no `/`, `?` or `#`),
  # `{+var}` (reserved expansion, any characters), `{/var}` (a `/segment`),
  # `{?a,b}` / `{&a,b}` (query parameters, each optional) and `{#var}`
  # (fragment). Variables are percent-decoded.
  #
  # Decoded values are checked against path traversal unless
  # *allow_unsafe* is set: single-segment variables may not contain `/`,
  # `\\` or NUL and may not be `.` or `..`; reserved (`{+var}`) values may
  # not contain NUL, `\\` or a `..` segment. `match` raises `Unsafe` for
  # those, so callers answer "not found" instead of trying other templates.
  class UriTemplate
    # Raised by `match` when the URI matches but a variable is unsafe.
    class Unsafe < Exception
    end

    getter template : String
    getter variables = [] of String

    @regex : Regex
    @query_vars = [] of String
    @reserved = Set(String).new

    def initialize(@template : String, @allow_unsafe : Bool = false)
      pattern = String.build do |io|
        io << "\\A"
        last = 0
        @template.scan(/\{([+#\/?&]?)([^}]+)\}/) do |m|
          io << Regex.escape(@template[last...m.begin(0)])
          last = m.end(0)
          op = m[1]
          names = m[2].split(',').map(&.strip.rstrip('*'))
          case op
          when ""
            names.each_with_index do |name, i|
              io << "," if i > 0
              io << "(?<" << group(name) << ">[^/?#,]*)"
            end
          when "+"
            @reserved.concat(names)
            names.each_with_index do |name, i|
              io << "," if i > 0
              io << "(?<" << group(name) << ">.*?)"
            end
          when "#"
            @reserved.concat(names)
            io << "#"
            names.each_with_index do |name, i|
              io << "," if i > 0
              io << "(?<" << group(name) << ">.*)"
            end
          when "/"
            names.each { |name| io << "/(?<" << group(name) << ">[^/?#]*)" }
          when "?", "&"
            # Query parameters are matched separately (order-insensitive).
            @query_vars.concat(names)
            names.each { |name| @variables << name }
            io << "(?:[?&].*)?"
          end
        end
        io << Regex.escape(@template[last..])
        io << "\\z"
      end
      @regex = Regex.new(pattern)
    end

    private def group(name : String) : String
      @variables << name
      "v#{@variables.size - 1}"
    end

    # The variables if *uri* matches, otherwise `nil`.
    def match(uri : String) : Hash(String, String)?
      m = @regex.match(uri) || return
      vars = {} of String => String
      @variables.each_with_index do |name, i|
        next if @query_vars.includes?(name)
        if value = m["v#{i}"]?
          vars[name] = check(name, URI.decode(value))
        end
      end
      unless @query_vars.empty?
        if query = uri.partition('?')[2].presence
          query.partition('#')[0].split('&').each do |pair|
            key, _, value = pair.partition('=')
            key = URI.decode(key)
            # `+` stays a plus: URIs are not form-encoded.
            vars[key] = check(key, URI.decode(value)) if @query_vars.includes?(key)
          end
        end
      end
      vars
    end

    def matches?(uri : String) : Bool
      !match(uri).nil?
    rescue Unsafe
      false
    end

    private def check(name : String, value : String) : String
      return value if @allow_unsafe
      unsafe = if @reserved.includes?(name)
                 value.includes?('\0') || value.includes?('\\') || value.split('/').includes?("..")
               else
                 value.includes?('/') || value.includes?('\\') || value.includes?('\0') || value == "." || value == ".."
               end
      raise Unsafe.new("unsafe value for #{name}") if unsafe
      value
    end

    # Expands the template with *vars* (simple and reserved expansions).
    def expand(vars : Hash(String, String)) : String
      @template.gsub(/\{([+#\/?&]?)([^}]+)\}/) do |_, m|
        op = m[1]
        names = m[2].split(',').map(&.strip.rstrip('*'))
        case op
        when "+" then names.map { |n| vars[n]? || "" }.join(",")
        when "#" then "#" + names.map { |n| vars[n]? || "" }.join(",")
        when "/" then names.map { |n| "/" + URI.encode_path_segment(vars[n]? || "") }.join
        when "?", "&"
          present = names.select { |n| vars.has_key?(n) }
          next "" if present.empty?
          (op == "?" ? "?" : "&") + present.map { |n| "#{n}=#{URI.encode_www_form(vars[n], space_to_plus: false)}" }.join("&")
        else
          names.map { |n| URI.encode_path_segment(vars[n]? || "") }.join(",")
        end
      end
    end
  end
end
