# frozen_string_literal: true

require "test_helper"

class Buffer::ClientTest < ActiveSupport::TestCase
  def with_response(path, status, body, &block)
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post(path) do |env|
        @sent, @headers = JSON.parse(env.body), env.request_headers
        [ status, { "Content-Type" => "application/json" }, body.to_json ]
      end
    end
    conn = Faraday.new { |f| f.request :json; f.response :json; f.adapter :test, stubs }
    client = Buffer::Client.new
    client.stub(:connection, conn) { block.call(client) }
  end

  test "query returns the data" do
    with_response("/", 200, { data: { "a" => 1 } }) do |client|
      assert_equal({ "a" => 1 }, client.query("{ a }", id: "x"))
      assert_equal({ "query" => "{ a }", "variables" => { "id" => "x" } }, @sent)
    end
  end

  test "query maps GraphQL error codes" do
    { "UNAUTHORIZED" => Buffer::PermanentError, "NOT_FOUND" => Buffer::NotFoundError,
      "RATE_LIMIT_EXCEEDED" => Buffer::RateLimitError, "UNEXPECTED" => Buffer::ApiError }.each do |code, error_class|
      with_response("/", 200, { data: nil, errors: [ { message: "no", extensions: { code: code } } ] }) do |client|
        assert_instance_of error_class, assert_raises(Buffer::Error) { client.query("{ a }") }
      end
    end
  end

  test "upload_from_url sends the file details and maps HTTP errors" do
    with_response("/uploads/url", 202, { id: "a1", status: "processing" }) do |client|
      assert_equal "a1", client.upload_from_url("https://x.test/v.mp4", filename: "v.mp4", organization_id: "o1")["id"]
      assert_equal "wait=30", @headers["Prefer"]
      assert_equal "o1", @sent.dig("metadata", "organizationId")
    end

    { 422 => Buffer::PermanentError, 429 => Buffer::RateLimitError, 502 => Buffer::ApiError }.each do |status, error_class|
      with_response("/uploads/url", status, { error: "no" }) do |client|
        assert_raises(error_class) { client.upload_from_url("https://x.test/v.mp4", filename: "v.mp4", organization_id: "o1") }
      end
    end
  end

  test "a network failure is retryable, and a missing key is not" do
    client = Buffer::Client.new
    client.stub(:connection, ->(*) { raise Faraday::TimeoutError }) do
      assert_raises(Buffer::ApiError) { client.query("{ a }") }
    end
    Buffer.stub(:api_key, nil) { assert_raises(Buffer::PermanentError) { client.query("{ a }") } }
  end
end
