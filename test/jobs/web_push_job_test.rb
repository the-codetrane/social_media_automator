# frozen_string_literal: true

require "test_helper"

class WebPushJobTest < ActiveSupport::TestCase
  setup do
    @subscription = push_subscriptions(:admin_phone)
    @vapid = { public_key: "test-public", private_key: "test-private", subject: "mailto:test@example.com" }
  end

  def with_vapid(creds = @vapid)
    Rails.application.credentials.stub(:vapid, creds) { yield }
  end

  test "sends the payload to the subscription's endpoint" do
    sent = nil
    with_vapid do
      WebPush.stub(:payload_send, ->(**kwargs) { sent = kwargs }) do
        WebPushJob.perform_now(@subscription.id, title: "Low on video", body: "5 left", url: "/media_assets")
      end
    end

    assert_equal @subscription.endpoint, sent[:endpoint]
    assert_equal @subscription.p256dh_key, sent[:p256dh]
    assert_equal "test-public", sent.dig(:vapid, :public_key)

    message = JSON.parse(sent[:message])
    assert_equal "Low on video", message["title"]
    assert_equal "5 left", message.dig("options", "body")
    assert_equal "/media_assets", message.dig("options", "data", "url")
  end

  # One tag per destination, so a second warning replaces the first on the
  # lock screen rather than stacking up.
  test "tags the notification with its destination" do
    sent = nil
    with_vapid do
      WebPush.stub(:payload_send, ->(**kwargs) { sent = kwargs }) do
        WebPushJob.perform_now(@subscription.id, title: "t", body: "b", url: "/media_assets")
      end
    end

    assert_equal "/media_assets", JSON.parse(sent[:message]).dig("options", "tag")
  end

  test "does nothing when the subscription has already been deleted" do
    with_vapid do
      WebPush.stub(:payload_send, ->(**) { flunk "should not have sent" }) do
        assert_nothing_raised { WebPushJob.perform_now(0, title: "t", body: "b") }
      end
    end
  end

  test "does nothing when no VAPID keys are configured" do
    with_vapid(nil) do
      WebPush.stub(:payload_send, ->(**) { flunk "should not have sent" }) do
        assert_nothing_raised { WebPushJob.perform_now(@subscription.id, title: "t", body: "b") }
      end
    end
  end

  # A dead endpoint is not worth retrying — the row is dropped so later
  # deliveries skip it.
  test "deletes the subscription when the push service reports it expired" do
    error = WebPush::ExpiredSubscription.new(Struct.new(:code, :body).new("410", "Gone"), "push.example.com")

    with_vapid do
      WebPush.stub(:payload_send, ->(**) { raise error }) do
        WebPushJob.perform_now(@subscription.id, title: "t", body: "b")
      end
    end

    assert_not PushSubscription.exists?(@subscription.id)
  end

  test "deletes the subscription when the push service reports it invalid" do
    error = WebPush::InvalidSubscription.new(Struct.new(:code, :body).new("404", "Not Found"), "push.example.com")

    with_vapid do
      WebPush.stub(:payload_send, ->(**) { raise error }) do
        WebPushJob.perform_now(@subscription.id, title: "t", body: "b")
      end
    end

    assert_not PushSubscription.exists?(@subscription.id)
  end
end
