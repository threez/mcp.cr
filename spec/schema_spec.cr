require "./spec_helper"

describe MCP::Schema do
  it "builds object schemas" do
    s = MCP::Schema.build do
      string :name, required: true, description: "n", enum: ["a", "b"], min_length: 1
      integer :count, minimum: 0, maximum: 10, default: 1
      number :ratio
      boolean :flag, default: false
      array :tags, :string, max_items: 3
      array :disks do
        integer :size, required: true
      end
      object :limits, required: true do
        integer :cpus
      end
    end
    any = s.to_any
    any["type"].should eq "object"
    any["required"].should eq json(["name", "limits"])
    any["properties"]["name"]["enum"].should eq json(["a", "b"])
    any["properties"]["count"]["default"].should eq 1
    any["properties"]["flag"]["default"].should be_false
    any["properties"]["tags"]["items"]["type"].should eq "string"
    any["properties"]["disks"]["items"]["properties"]["size"]["type"].should eq "integer"
    any["properties"]["limits"]["properties"]["cpus"]["type"].should eq "integer"
  end

  it "uses additionalProperties false for empty schemas" do
    MCP::Schema.new.to_any.should eq json({"type" => "object", "additionalProperties" => false})
  end

  it "rejects duplicate properties and unknown item types" do
    expect_raises(ArgumentError, /duplicate/) { MCP::Schema.build { string :a; string :a } }
    expect_raises(ArgumentError, /unknown item type/) { MCP::Schema.build { array :a, :thing } }
  end

  describe ".validate" do
    schema = MCP::Schema.build do
      string :name, required: true, min_length: 2, pattern: "^[a-z]+$"
      integer :count, minimum: 1, maximum: 5
      number :ratio
      boolean :flag
      array :tags, :string, max_items: 2, unique_items: true
      string :mode, enum: ["fast", "slow"]
      object :nested do
        integer :x, required: true
      end
    end.strict.to_any

    it "accepts valid input" do
      MCP::Schema.validate(schema, json({"name" => "ab", "count" => 2, "ratio" => 1, "flag" => true,
                                         "tags" => ["a"], "mode" => "fast", "nested" => {"x" => 1}})).should be_empty
    end

    it "accepts integral floats as integers" do
      MCP::Schema.validate(schema, json({"name" => "ab", "count" => 2.0})).should be_empty
    end

    [
      { {"count" => 1}, /missing required property "name"/ },
      { {"name" => 5}, /expected string, got integer/ },
      { {"name" => "a"}, /at least 2 characters/ },
      { {"name" => "AB"}, /must match/ },
      { {"name" => "ab", "count" => 0}, /must be >= 1/ },
      { {"name" => "ab", "count" => 9}, /must be <= 5/ },
      { {"name" => "ab", "count" => 1.5}, /expected integer/ },
      { {"name" => "ab", "flag" => "yes"}, /expected boolean/ },
      { {"name" => "ab", "tags" => ["a", "b", "c"]}, /at most 2 items/ },
      { {"name" => "ab", "tags" => ["a", "a"]}, /unique/ },
      { {"name" => "ab", "tags" => [1]}, /\$\.tags\[0\]: expected string/ },
      { {"name" => "ab", "mode" => "medium"}, /must be one of/ },
      { {"name" => "ab", "nested" => {} of String => Int32}, /\$\.nested: missing required property "x"/ },
      { {"name" => "ab", "extra" => 1}, /unexpected property "extra"/ },
    ].each do |input, message|
      it "reports #{message.as(Regex).source}" do
        errors = MCP::Schema.validate(schema, json(input))
        errors.join("\n").should match(message.as(Regex))
      end
    end

    it "supports anyOf, oneOf, allOf, not and const" do
      any_of = json({"anyOf" => [{"type" => "string"}, {"type" => "integer"}]})
      MCP::Schema.valid?(any_of, json(1)).should be_true
      MCP::Schema.valid?(any_of, json(true)).should be_false
      one_of = json({"oneOf" => [{"type" => "integer"}, {"type" => "number"}]})
      MCP::Schema.valid?(one_of, json(1)).should be_false
      MCP::Schema.valid?(one_of, json(1.5)).should be_true
      MCP::Schema.valid?(json({"allOf" => [{"minimum" => 1}, {"maximum" => 3}]}), json(4)).should be_false
      MCP::Schema.valid?(json({"not" => {"type" => "null"}}), json(nil)).should be_false
      MCP::Schema.valid?(json({"const" => {"a" => [1, 2]}}), json({"a" => [1, 2]})).should be_true
      MCP::Schema.valid?(json(false), json(1)).should be_false
      MCP::Schema.valid?(json(true), json(1)).should be_true
    end
  end

  describe ".header_paths" do
    it "finds statically reachable header parameters" do
      schema = MCP::Schema.build do
        string :region, header: "Region"
        object :target do
          integer :shard, header: "Shard"
        end
      end.to_any
      params = MCP::Schema.header_paths(schema)
      params.map(&.path).should eq [["region"], ["target", "shard"]]
      params.map(&.name).should eq ["Region", "Shard"]
    end

    [
      { %({"type":"object","properties":{"a":{"type":"string","x-mcp-header":""}}}), /must not be empty/ },
      { %({"type":"object","properties":{"a":{"type":"string","x-mcp-header":"Bad Name"}}}), /valid header token/ },
      { %({"type":"object","properties":{"a":{"type":"number","x-mcp-header":"A"}}}), /string, integer or boolean/ },
      { %({"type":"object","properties":{"a":{"type":"array","items":{"type":"string","x-mcp-header":"A"}}}}), /statically reachable/ },
      { %({"type":"object","anyOf":[{"properties":{"a":{"type":"string","x-mcp-header":"A"}}}]}), /statically reachable/ },
      { %({"type":"object","properties":{"a":{"type":"string","x-mcp-header":"A"},"b":{"type":"string","x-mcp-header":"a"}}}), /duplicate/ },
    ].each do |schema, message|
      it "rejects #{message.as(Regex).source}" do
        expect_raises(ArgumentError, message) { MCP::Schema.header_paths(JSON.parse(schema)) }
      end
    end

    it "is enforced when registering tools" do
      expect_raises(ArgumentError, /tool "t": x-mcp-header/) do
        MCP::Server.build(name: "x", version: "1") do
          tool "t" do
            input(json({"type" => "object", "properties" => {"a" => {"type" => "number", "x-mcp-header" => "A"}}}))
            call { |_a, _c| nil }
          end
        end
      end
    end
  end

  it "checks elicitation schemas are flat" do
    MCP::Schema.check_elicitation!(MCP::Schema.build { string :a; boolean :b; array :c, :string, enum: ["x"] }.to_any)
    expect_raises(ArgumentError) { MCP::Schema.check_elicitation!(MCP::Schema.build { object(:o) { string :a } }.to_any) }
  end

  it "serializes canonically" do
    MCP::Schema.canonical_json(json({"b" => 1, "a" => [2.0, {"d" => 1, "c" => 2}]})).should eq %({"a":[2,{"c":2,"d":1}],"b":1})
  end
end

describe MCP::HeaderValue do
  {
    "us-west1"           => "us-west1",
    "Hello, 世界"          => "=?base64?SGVsbG8sIOS4lueVjA==?=",
    " padded "           => "=?base64?IHBhZGRlZCA=?=",
    "line1\nline2"       => "=?base64?bGluZTEKbGluZTI=?=",
    "=?base64?literal?=" => "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?=",
  }.each do |value, encoded|
    it "encodes #{value.inspect} as in the spec examples" do
      MCP::HeaderValue.encode(value).should eq encoded
      MCP::HeaderValue.decode(encoded).should eq value
    end
  end

  it "encodes primitives" do
    MCP::HeaderValue.encode(json(42)).should eq "42"
    MCP::HeaderValue.encode(json(-7)).should eq "-7"
    MCP::HeaderValue.encode(json(true)).should eq "true"
  end

  it "compares numerically and rejects invalid encodings" do
    MCP::HeaderValue.matches?("42.0", json(42)).should be_true
    MCP::HeaderValue.matches?("43", json(42)).should be_false
    MCP::HeaderValue.matches?("true", json(true)).should be_true
    MCP::HeaderValue.decode("=?base64?!!!?=").should be_nil
    MCP::HeaderValue.decode("caf\u00e9").should be_nil
  end
end

describe MCP::UriTemplate do
  it "matches simple, reserved, path and query expressions" do
    MCP::UriTemplate.new("demo://items/{id}").match("demo://items/a%20b").should eq({"id" => "a b"})
    MCP::UriTemplate.new("demo://items/{id}").match("demo://items/a/b").should be_nil
    MCP::UriTemplate.new("file://{+path}").match("file:///etc/hosts").should eq({"path" => "/etc/hosts"})
    MCP::UriTemplate.new("x://r{/a}{/b}").match("x://r/1/2").should eq({"a" => "1", "b" => "2"})
    MCP::UriTemplate.new("x://s{?q,lang}").match("x://s?lang=en&q=hi").should eq({"q" => "hi", "lang" => "en"})
    MCP::UriTemplate.new("x://s{?q}").match("x://s").should eq({} of String => String)
    MCP::UriTemplate.new("x://a.b/{id}").match("x://aXb/1").should be_nil
  end

  it "expands" do
    MCP::UriTemplate.new("demo://items/{id}{?q}").expand({"id" => "a b", "q" => "x"}).should eq "demo://items/a%20b?q=x"
  end
end

describe MCP::ToolResult do
  it "normalizes handler return values" do
    MCP::ToolResult.from("hi").content.first.as(MCP::Protocol::TextContent).text.should eq "hi"
    MCP::ToolResult.from(nil).content.should be_empty
    MCP::ToolResult.from(MCP.text("x")).content.size.should eq 1
    r = MCP::ToolResult.from(json({"a" => 1}))
    r.structured.should eq json({"a" => 1})
    r.content.first.as(MCP::Protocol::TextContent).text.should eq %({"a":1})
    MCP::ToolResult.error("bad").to_h["isError"].should be_true
  end

  it "serializes content blocks with their type" do
    blocks = [MCP.text("t"), MCP::Protocol::ImageContent.from_bytes(Bytes[1, 2], "image/png"),
              MCP::Protocol::ResourceLink.new("x://y", "y"),
              MCP::Protocol::EmbeddedResource.new(MCP::Protocol::ResourceContents.blob("x://b", Bytes[0], "application/octet-stream"))] of MCP::Protocol::Content
    parsed = Array(MCP::Protocol::Content).from_json(blocks.to_json)
    parsed.map(&.class).should eq [MCP::Protocol::TextContent, MCP::Protocol::ImageContent, MCP::Protocol::ResourceLink, MCP::Protocol::EmbeddedResource]
    json(blocks)[1]["mimeType"].should eq "image/png"
    parsed[3].as(MCP::Protocol::EmbeddedResource).resource.bytes.should eq Bytes[0]
  end

  it "caps completion values at 100" do
    c = MCP::CompletionResult.new((1..150).map(&.to_s))
    c.values.size.should eq 100
    c.total.should eq 150
    c.has_more?.should be_true
  end
end
