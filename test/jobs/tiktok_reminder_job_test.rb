# frozen_string_literal: true

require "test_helper"

class TikTokReminderJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup { @post = planned_posts(:due_tiktok_post) }

  test "reminds the owner once and leaves the post scheduled" do
    assert_enqueued_jobs 1, only: NotifyUserJob do
      2.times { TikTokReminderJob.perform_now(@post.id) }
    end

    assert @post.reload.scheduled?
    job = enqueued_jobs.find { |j| j["job_class"] == "NotifyUserJob" }
    assert_equal @post.user_id, job["arguments"].first
  end

  test "reminds again after the post is rescheduled" do
    TikTokReminderJob.perform_now(@post.id)
    @post.update_columns(scheduled_at: 1.minute.ago)

    assert_enqueued_jobs 1, only: NotifyUserJob do
      TikTokReminderJob.perform_now(@post.id)
    end
  end

  test "ignores posts that are no longer scheduled or are not for tiktok" do
    @post.update!(status: :published, published_at: Time.current)

    assert_no_enqueued_jobs do
      TikTokReminderJob.perform_now(@post.id)
      TikTokReminderJob.perform_now(planned_posts(:due_instagram_post).id)
    end
  end
end
