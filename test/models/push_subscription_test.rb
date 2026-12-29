# frozen_string_literal: true

require "test_helper"

class PushSubscriptionTest < ActiveSupport::TestCase
  test "requires the endpoint and both keys" do
    subscription = PushSubscription.new(user: users(:admin))

    assert_not subscription.valid?
    assert_includes subscription.errors.attribute_names, :endpoint
    assert_includes subscription.errors.attribute_names, :p256dh_key
    assert_includes subscription.errors.attribute_names, :auth_key
  end

  test "requires a user" do
    subscription = PushSubscription.new(
      endpoint: "https://push.example.com/x", p256dh_key: "k", auth_key: "a"
    )

    assert_not subscription.valid?
    assert_includes subscription.errors.attribute_names, :user
  end

  # The endpoint is the device's identity — two rows for one endpoint would
  # send every notification twice.
  test "rejects a duplicate endpoint" do
    duplicate = PushSubscription.new(
      user: users(:one),
      endpoint: push_subscriptions(:admin_phone).endpoint,
      p256dh_key: "k", auth_key: "a"
    )

    assert_not duplicate.valid?
    assert_includes duplicate.errors.attribute_names, :endpoint
  end

  test "a deleted user takes their devices with them" do
    user = users(:admin)
    assert_difference "PushSubscription.count", -user.push_subscriptions.count do
      user.destroy
    end
  end
end
