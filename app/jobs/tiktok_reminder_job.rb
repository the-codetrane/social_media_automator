# frozen_string_literal: true

# Tells the owner that a scheduled TikTok post is due, so they can post it in
# TikTok Studio. TikTok only lets audited apps post publicly, and this one is for
# Cain & Co. only, so it does not qualify.
#
# The post stays scheduled until it is marked as posted. The dispatcher picks it
# up again on every run until then, so the reminder is recorded and sent once.
class TikTokReminderJob < ApplicationJob
  queue_as :default

  # @param planned_post_id [Integer]
  def perform(planned_post_id)
    planned_post = PlannedPost.find(planned_post_id)
    return unless planned_post.tiktok? && planned_post.scheduled?

    # Keyed on the time, so a rescheduled post is due a new reminder.
    payload = planned_post.platform_payload.to_h
    due     = planned_post.scheduled_at.iso8601
    return if payload["reminded_for"] == due

    # Skips validation: scheduled_at is in the past by now, which is invalid.
    planned_post.update_columns(platform_payload: payload.merge("reminded_for" => due), updated_at: Time.current)

    NotifyUserJob.perform_later(planned_post.user_id,
      title: "Time to post to TikTok",
      body:  planned_post.caption.to_s.truncate(100).presence || "A scheduled TikTok video is due.",
      url:   Rails.application.routes.url_helpers.planned_post_path(planned_post))
  end
end
