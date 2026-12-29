# frozen_string_literal: true

# Delivers one notification to one browser endpoint.
#
# A push endpoint dies when the user clears site data, uninstalls the Home
# Screen app, or the browser rotates it. The push service reports that as
# ExpiredSubscription / InvalidSubscription, which is not an error worth
# retrying — the row is deleted so the next delivery skips it.
class WebPushJob < ApplicationJob
  queue_as :default

  # @param subscription_id [Integer]
  # @param title [String] notification title
  # @param body [String] notification body
  # @param url [String] path the notification opens when tapped
  def perform(subscription_id, title:, body:, url: "/")
    subscription = PushSubscription.find_by(id: subscription_id)
    return unless subscription

    vapid = Rails.application.credentials.vapid
    return Rails.logger.warn("[WebPushJob] No VAPID keys configured, skipping") if vapid.blank?

    payload = {
      title: title,
      options: {
        body: body,
        data: { url: url },
        icon: "/icon.png",
        badge: "/icon.png",
        # One tag per kind of alert, so a second low-inventory warning replaces
        # the first on the lock screen instead of stacking.
        tag: url
      }
    }.to_json

    WebPush.payload_send(
      message:  payload,
      endpoint: subscription.endpoint,
      p256dh:   subscription.p256dh_key,
      auth:     subscription.auth_key,
      vapid: {
        public_key:  vapid[:public_key],
        private_key: vapid[:private_key],
        subject:     vapid[:subject].presence || "mailto:booking@cainandco.band"
      },
      ttl: 86_400
    )
  rescue WebPush::ExpiredSubscription, WebPush::InvalidSubscription
    subscription&.destroy
  end
end
