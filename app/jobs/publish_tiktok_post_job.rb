# frozen_string_literal: true

# Publishes one TikTok post through Buffer, coming back every minute until it is live.
class PublishTikTokPostJob < ApplicationJob
  queue_as :default

  # The dispatcher enqueues a due post again on every run until it is published,
  # and two runs at once could each create a post.
  limits_concurrency to: 1, key: ->(planned_post_id) { planned_post_id }, duration: 15.minutes

  MARK_FAILED = proc do |job, error|
    PlannedPost.find_by(id: job.arguments.first)&.mark_failed!(error.message)
    Rails.logger.error("[PublishTikTokPostJob] Failed for PlannedPost##{job.arguments.first}: #{error.message}")
  end

  # The last matching rule wins, so the catch-all has to come first. It takes
  # PermanentError, which no retry can fix.
  discard_on Buffer::Error, &MARK_FAILED

  retry_on Buffer::PendingError,   wait: 1.minute, attempts: 30, &MARK_FAILED
  retry_on Buffer::RateLimitError, wait: 1.hour,   attempts: 5,  &MARK_FAILED
  retry_on Buffer::ApiError,       wait: 1.minute, attempts: 5,  &MARK_FAILED

  # @param planned_post_id [Integer]
  def perform(planned_post_id)
    planned_post = PlannedPost.find(planned_post_id)
    return unless planned_post.tiktok?

    # Publishing a failed post by hand starts it over. A retry that finds one is
    # from a duplicate job, and the post has already been given up on.
    planned_post.update_columns(status: :draft) if planned_post.failed? && executions == 1
    return unless planned_post.draft? || planned_post.scheduled?

    Buffer::TikTokPublisher.new.publish(planned_post)
  end
end
