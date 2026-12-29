# frozen_string_literal: true

require "test_helper"

class NotifyUserJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  def with_vapid(creds = { public_key: "test-public", private_key: "test-private" })
    Rails.application.credentials.stub(:vapid, creds) { yield }
  end

  test "queues one delivery per registered device" do
    user = users(:admin)
    assert_equal 2, user.push_subscriptions.count

    with_vapid do
      assert_enqueued_jobs 2, only: WebPushJob do
        NotifyUserJob.perform_now(user.id, title: "t", body: "b")
      end
    end
  end

  test "passes the notification through to each device" do
    with_vapid do
      assert_enqueued_with(job: WebPushJob,
                           args: [ push_subscriptions(:admin_laptop).id,
                                   { title: "Low on video", body: "5 left", url: "/media_assets" } ]) do
        NotifyUserJob.perform_now(users(:admin).id, title: "Low on video", body: "5 left", url: "/media_assets")
      end
    end
  end

  test "is a no-op for a user with no devices" do
    with_vapid do
      assert_no_enqueued_jobs(only: WebPushJob) do
        NotifyUserJob.perform_now(users(:two).id, title: "t", body: "b")
      end
    end
  end

  test "sends nothing when VAPID is not configured" do
    with_vapid(nil) do
      assert_no_enqueued_jobs(only: WebPushJob) do
        NotifyUserJob.perform_now(users(:admin).id, title: "t", body: "b")
      end
    end
  end
end
