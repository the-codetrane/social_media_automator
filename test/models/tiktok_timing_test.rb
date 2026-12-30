# frozen_string_literal: true

require "test_helper"

class TikTokTimingTest < ActiveSupport::TestCase
  def video(time, views, watched = nil)
    TikTokVideo.new(published_at: Time.zone.parse(time), views: views, average_seconds_watched: watched)
  end

  test "groups by Central time of day and day of the week, in order" do
    timing = TikTokTiming.new([
      video("2025-07-28 17:04 UTC", 700, 6.0), video("2025-07-25 17:04 UTC", 100), video("2025-07-23 17:04 UTC", 200, 4.0),
      video("2025-07-29 02:30 UTC", 50), video("2025-07-29 07:00 UTC", 60)
    ])

    midday, night = timing.by_time
    assert_equal [ "Midday (11 AM–2 PM)", 3, 200, [ 100, 700 ], 5.0 ],
                 [ midday.name, midday.count, midday.median_views, midday.view_range, midday.median_seconds_watched ]
    assert_equal [ "Night (9 PM–5 AM)", 2, 55.0 ], [ night.name, night.count, night.median_views ]
    assert_nil night.median_seconds_watched
    assert_equal %w[Monday Tuesday Wednesday Friday], timing.by_day.map(&:name)
  end

  test "is comparable once two times of day have enough videos" do
    noon    = Array.new(8) { video("2025-07-28 12:00", 1) }
    evening = Array.new(8) { video("2025-07-28 18:00", 1) }

    assert_not TikTokTiming.new(noon + evening.first(7)).comparable?
    assert TikTokTiming.new(noon + evening).comparable?
  end

  test "leaves out videos from the last week" do
    TikTokVideo.create!(buffer_post_id: "new", published_at: 6.days.ago)
    old = TikTokVideo.create!(buffer_post_id: "old", published_at: 8.days.ago)
    assert_equal [ old ], TikTokTiming.new.videos
  end
end
