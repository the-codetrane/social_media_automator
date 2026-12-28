# frozen_string_literal: true

# Fans one notification out to every device a user has registered.
#
# Users with no subscriptions are a no-op, so callers do not have to check.
class NotifyUserJob < ApplicationJob
  queue_as :default

  # @param user_id [Integer]
  def perform(user_id, title:, body:, url: "/")
    return if Rails.application.credentials.dig(:vapid, :public_key).blank?

    PushSubscription.where(user_id: user_id).find_each do |subscription|
      WebPushJob.perform_later(subscription.id, title: title, body: body, url: url)
    end
  end
end
