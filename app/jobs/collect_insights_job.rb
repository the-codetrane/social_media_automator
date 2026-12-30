# frozen_string_literal: true

# Fetches a published post's metrics from the platform and caches them on the
# record, so the Insights page reads stored numbers instead of calling Meta on
# every render.
#
# Enqueued 24 hours after a successful publish and again at 7 days: reach and
# saves keep climbing for a few days, and a single early reading understates
# an evergreen post.
#
# Only Instagram and Facebook are supported. TikTok's numbers come from
# CollectTikTokMetricsJob, and YouTube has no InsightsService here, so those
# posts are skipped rather than failed.
#
# Rate limits are the reason this takes an id rather than a batch: Meta counts
# insights calls per hour per user, and Instagram::ApiClient already retries
# a RateLimitError after an hour. One post per job means a throttled post
# waits on its own instead of stalling the rest of the batch.
class CollectInsightsJob < ApplicationJob
  queue_as :default

  SUPPORTED_PLATFORMS = %w[instagram facebook].freeze

  # Giving up is logged, never fatal: a post that published fine but whose
  # metrics could not be read is still published.
  GIVE_UP = proc do |job, error|
    Rails.logger.error("[CollectInsightsJob] Gave up on PlannedPost##{job.arguments.first}: #{error.message}")
  end

  discard_on Instagram::Error, &GIVE_UP
  retry_on Instagram::RateLimitError, wait: 1.hour, attempts: 3, &GIVE_UP
  retry_on Instagram::ApiError, wait: :polynomially_longer, attempts: 3, &GIVE_UP

  # @param planned_post_id [Integer]
  def perform(planned_post_id)
    post = PlannedPost.find(planned_post_id)

    unless post.published? && post.external_post_id.present?
      Rails.logger.info("[CollectInsightsJob] PlannedPost##{planned_post_id} is not published, skipping")
      return
    end

    unless SUPPORTED_PLATFORMS.include?(post.platform)
      Rails.logger.info("[CollectInsightsJob] No insights service for #{post.platform}, skipping")
      return
    end

    insights = fetch(post)
    post.update_column(:cached_insights, insights)

    Rails.logger.info("[CollectInsightsJob] Cached insights for PlannedPost##{planned_post_id}")
  end

  private

  def fetch(post)
    if post.facebook?
      Facebook::InsightsService.new(post.user).fetch(post)
    else
      Instagram::InsightsService.new(post.user).fetch(post.external_post_id)
    end
  end
end
