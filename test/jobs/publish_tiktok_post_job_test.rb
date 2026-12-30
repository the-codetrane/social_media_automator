# frozen_string_literal: true

require "test_helper"

class PublishTikTokPostJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup { @post = planned_posts(:due_tiktok_post) }

  # Runs the job with a publisher that raises the error, or succeeds without one.
  def run_job(job = PublishTikTokPostJob.new(@post.id), error: nil)
    @published = 0
    publisher  = Object.new
    publisher.define_singleton_method(:publish) { |_| raise error if error }
    Buffer::TikTokPublisher.stub(:new, -> { @published += 1; publisher }) { job.perform_now }
  end

  [ Buffer::PendingError, Buffer::RateLimitError, Buffer::ApiError ].each do |error_class|
    test "#{error_class} is retried and leaves the post scheduled" do
      assert_enqueued_jobs(1, only: PublishTikTokPostJob) { run_job(error: error_class.new("wait")) }
      assert @post.reload.scheduled?
    end
  end

  test "a permanent error fails the post straight away with the reason" do
    assert_no_enqueued_jobs(only: PublishTikTokPostJob) { run_job(error: Buffer::PermanentError.new("Reconnect it")) }
    assert @post.reload.failed?
    assert_equal "Reconnect it", @post.failure_reason
  end

  test "a post fails once its retries run out" do
    job = PublishTikTokPostJob.new(@post.id)
    job.exception_executions = { "[Buffer::PendingError]" => 29 }
    assert_no_enqueued_jobs(only: PublishTikTokPostJob) { run_job(job, error: Buffer::PendingError.new("not yet")) }
    assert @post.reload.failed?
  end

  test "publishing a failed post again survives its retries" do
    @post.mark_failed!("rejected")
    job = PublishTikTokPostJob.new(@post.id)

    2.times do
      run_job(job, error: Buffer::PendingError.new("wait"))
      assert_equal 1, @published
      assert @post.reload.draft?
    end
  end

  test "skips a duplicate's retry on a failed post, published posts and other platforms" do
    @post.mark_failed!("rejected")
    job = PublishTikTokPostJob.new(@post.id)
    job.executions = 1
    run_job(job)
    assert_equal 0, @published

    @post.update!(status: :published, published_at: Time.current)
    run_job
    assert_equal 0, @published

    run_job(PublishTikTokPostJob.new(planned_posts(:draft_post).id))
    assert_equal 0, @published
  end
end
