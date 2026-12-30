# frozen_string_literal: true

require "test_helper"

class CollectTikTokMetricsJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  def run_job(error: nil, key: "key")
    sync = Object.new
    sync.define_singleton_method(:run) { error ? raise(error) : 1 }
    Buffer.stub(:api_key, key) do
      Buffer::TikTokMetricsSync.stub(:new, -> { @ran = true; sync }) { CollectTikTokMetricsJob.perform_now }
    end
  end

  test "syncs only when Buffer is set up" do
    run_job(key: nil)
    assert_nil @ran
    run_job
    assert @ran
  end

  test "retries a passing problem and gives up quietly on a permanent one" do
    assert_enqueued_jobs(1) { run_job(error: Buffer::ApiError.new("down")) }
    assert_no_enqueued_jobs { run_job(error: Buffer::PermanentError.new("no channel")) }
  end
end
