require "./spec_helper"

describe MCP::JSONRPC do
  describe ".parse" do
    it "parses requests with integer and string ids" do
      r = MCP::JSONRPC.parse(%({"jsonrpc":"2.0","id":7,"method":"tools/list"})).as(MCP::JSONRPC::Request)
      r.id.should eq 7_i64
      r.method.should eq "tools/list"
      r.params.should be_nil
      MCP::JSONRPC.parse(%({"jsonrpc":"2.0","id":"a","method":"x","params":{"k":1}})).as(MCP::JSONRPC::Request).id.should eq "a"
    end

    it "parses notifications" do
      n = MCP::JSONRPC.parse(%({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}))
      n.should be_a(MCP::JSONRPC::Notification)
    end

    it "parses result and error responses" do
      r = MCP::JSONRPC.parse(%({"jsonrpc":"2.0","id":1,"result":{"a":1}})).as(MCP::JSONRPC::Response)
      r.result!["a"].should eq 1
      e = MCP::JSONRPC.parse(%({"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"nope"}})).as(MCP::JSONRPC::Response)
      e.error?.should be_true
      expect_raises(MCP::Error, "nope") { e.result! }
      # error responses may omit the id
      MCP::JSONRPC.parse(%({"jsonrpc":"2.0","error":{"code":-32700,"message":"x"}})).as(MCP::JSONRPC::Response).id.should be_nil
    end

    it "parses batches" do
      batch = MCP::JSONRPC.parse(%([{"jsonrpc":"2.0","id":1,"method":"a"},{"jsonrpc":"2.0","method":"b"}]))
      batch.as(Array).size.should eq 2
    end

    {
      %({"jsonrpc":"2.0","id":1,"method":"x"), MCP::ErrorCode::PARSE_ERROR,
      %([]), MCP::ErrorCode::INVALID_REQUEST,
      %("hello"), MCP::ErrorCode::INVALID_REQUEST,
      %({"id":1,"method":"x"}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"1.0","id":1,"method":"x"}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","id":null,"method":"x"}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","id":1.5,"method":"x"}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","id":{},"method":"x"}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","id":1,"method":5}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","id":1,"method":"x","params":[1]}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","id":1}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","result":{}}), MCP::ErrorCode::INVALID_REQUEST,
      %({"jsonrpc":"2.0","id":1,"error":{"message":"no code"}}), MCP::ErrorCode::INVALID_REQUEST,
    }.each_slice(2) do |(input, code)|
      it "rejects #{input} with #{code}" do
        err = expect_raises(MCP::Error) { MCP::JSONRPC.parse(input.as(String)) }
        err.code.should eq code
      end
    end
  end

  it "serializes errors without an id when unknown" do
    s = MCP::JSONRPC.error(nil, MCP::Error.new(-32700, "bad"))
    JSON.parse(s).as_h.has_key?("id").should be_false
    JSON.parse(MCP::JSONRPC.error(3_i64, MCP::Error.invalid_params("x", json({"a" => 1}))))["error"]["data"]["a"].should eq 1
  end

  it "round-trips requests and notifications" do
    req = MCP::JSONRPC::Request.new("x", "m", {"a" => JSON::Any.new(1_i64)})
    MCP::JSONRPC.parse(req.to_json).as(MCP::JSONRPC::Request).params.should eq req.params
    MCP::JSONRPC.notification("n").should eq %({"jsonrpc":"2.0","method":"n"})
  end
end
