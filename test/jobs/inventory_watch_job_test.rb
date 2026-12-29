# frozen_string_literal: true

require "test_helper"

class InventoryWatchJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    AppSetting.delete_all
    # Start from a clean pool so each test states its own inventory.
    MediaAsset.update_all(archived_at: Time.current, published_at: nil)
  end

  # available / (consumed per day) — 5 videos against 30 consumed in 60 days
  # (0.5 a day) is 10 days of runway, under the 14-day floor.
  test "notifies subscribers when a type drops below the runway floor" do
    stock(:video, available: 5, consumed: 30)

    assert_enqueued_with(job: NotifyUserJob) do
      InventoryWatchJob.perform_now
    end
  end

  test "stays quiet when runway is comfortable" do
    stock(:video, available: 60, consumed: 30)

    assert_no_enqueued_jobs(only: NotifyUserJob) do
      InventoryWatchJob.perform_now
    end
  end

  # Nothing of the type has been published, so there is no rate to project.
  test "stays quiet when a type has never been consumed" do
    stock(:video, available: 1, consumed: 0)

    assert_no_enqueued_jobs(only: NotifyUserJob) do
      InventoryWatchJob.perform_now
    end
  end

  test "does not warn twice about the same type inside the quiet period" do
    stock(:video, available: 5, consumed: 30)
    InventoryWatchJob.perform_now

    assert_no_enqueued_jobs(only: NotifyUserJob) do
      InventoryWatchJob.perform_now
    end
  end

  test "warns again once the runway has fallen a tier" do
    stock(:video, available: 5, consumed: 30)
    InventoryWatchJob.perform_now

    # 5 assets at 0.5 a day was 10 days of runway. Archive all but one and it
    # is 2 days — more than a tier below, so it speaks up inside the quiet
    # period.
    keep = MediaAsset.available.where(media_type: :video).first
    MediaAsset.available.where(media_type: :video).where.not(id: keep.id)
      .update_all(archived_at: Time.current)

    assert_enqueued_with(job: NotifyUserJob) do
      InventoryWatchJob.perform_now
    end
  end

  test "records the runway it warned about" do
    stock(:video, available: 5, consumed: 30)
    InventoryWatchJob.perform_now

    recorded = JSON.parse(AppSetting.get("inventory_watch.last_notified.video"))
    assert_equal 10, recorded["runway"]
    assert recorded["at"].present?
  end

  private

  # Creates `available` unpublished assets of the type and `consumed` assets
  # stamped as published inside the lookback window.
  def stock(media_type, available:, consumed:)
    available.times do |i|
      MediaAsset.create!(
        external_id: "avail-#{media_type}-#{i}", media_type: media_type,
        status: :processed, first_seen_at: 1.day.ago
      )
    end

    consumed.times do |i|
      MediaAsset.create!(
        external_id: "used-#{media_type}-#{i}", media_type: media_type,
        status: :processed, first_seen_at: 90.days.ago,
        published_at: (i % 59).days.ago
      )
    end
  end
end
