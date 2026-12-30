# frozen_string_literal: true

require "test_helper"

class PushSubscriptionsControllerTest < ActionDispatch::IntegrationTest
  setup { sign_in_as(users(:admin)) }

  test "registers a new endpoint for the signed-in user" do
    assert_difference "PushSubscription.count", 1 do
      post push_subscriptions_path, params: {
        push_subscription: {
          endpoint: "https://web.push.apple.com/brand-new-endpoint",
          p256dh_key: "BJ2new_key", auth_key: "new_auth", user_agent: "Safari"
        }
      }
    end

    assert_response :created
    assert_equal users(:admin), PushSubscription.order(:created_at).last.user
  end

  # The browser re-subscribes on every load once permission is granted, so the
  # same endpoint must update in place rather than pile up rows.
  test "updates the keys of an endpoint already registered" do
    existing = push_subscriptions(:admin_phone)

    assert_no_difference "PushSubscription.count" do
      post push_subscriptions_path, params: {
        push_subscription: {
          endpoint: existing.endpoint, p256dh_key: "BJ2rotated", auth_key: "rotated_auth"
        }
      }
    end

    assert_response :created
    assert_equal "BJ2rotated", existing.reload.p256dh_key
  end

  test "rejects a request with no subscription params" do
    post push_subscriptions_path, params: {}
    assert_response :bad_request
  end

  test "requires authentication" do
    sign_out
    post push_subscriptions_path, params: {
      push_subscription: { endpoint: "https://example.com/x", p256dh_key: "k", auth_key: "a" }
    }
    assert_redirected_to new_session_path
  end
end
