# frozen_string_literal: true

# Copies TikTok numbers from Buffer, which refreshes them once a day.
class CollectTikTokMetricsJob < ApplicationJob
  queue_as :default

  GIVE_UP = proc { |_job, error| Rails.logger.error("[CollectTikTokMetricsJob] #{error.message}") }

  # The next day's run catches up on anything missed.
  discard_on Buffer::Error, &GIVE_UP
  retry_on Buffer::ApiError, Buffer::RateLimitError, wait: 1.hour, attempts: 3, &GIVE_UP

  def perform
    return unless Buffer.configured?

    saved = Buffer::TikTokMetricsSync.new.run
    Rails.logger.info("[CollectTikTokMetricsJob] Saved numbers for #{saved} TikTok videos")
  end
end
