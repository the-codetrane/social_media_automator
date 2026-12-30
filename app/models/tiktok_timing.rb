# frozen_string_literal: true

# Compares TikTok videos by when they were posted, in the app's time zone.
#
# Uses medians, because one hit would carry an average.
class TikTokTiming
  # Name and the hours it covers. Night wraps around midnight.
  SLOTS = {
    "Morning (5–11 AM)"      => 5...11,
    "Midday (11 AM–2 PM)"    => 11...14,
    "Afternoon (2–5 PM)"     => 14...17,
    "Evening (5–9 PM)"       => 17...21,
    "Night (9 PM–5 AM)"      => nil
  }.freeze

  # Fewer videos than this say more about the videos than about the time.
  ENOUGH_VIDEOS = 8

  Row = Data.define(:name, :videos) do
    def count        = videos.size
    def enough?      = count >= ENOUGH_VIDEOS
    def median_views = median(videos.map(&:views))
    def view_range   = videos.map(&:views).minmax

    # nil when TikTok reported no watch time for any of them.
    def median_seconds_watched = median(videos.filter_map(&:average_seconds_watched))

    private

    def median(values)
      return if values.empty?

      sorted = values.sort
      middle = sorted.size / 2
      sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
    end
  end

  attr_reader :videos

  def initialize(videos = TikTokVideo.settled)
    @videos = videos.to_a
  end

  def by_time
    rows(SLOTS.keys) { |video| slot(video.published_at.hour) }
  end

  def by_day
    rows(Date::DAYNAMES.rotate) { |video| video.published_at.strftime("%A") }
  end

  # Whether two or more times of day have enough videos to be compared.
  def comparable?
    by_time.count(&:enough?) >= 2
  end

  private

  def rows(names, &)
    groups = videos.group_by(&)
    names.filter_map { |name| Row.new(name: name, videos: groups[name]) if groups[name] }
  end

  def slot(hour)
    SLOTS.find { |_, hours| hours.nil? || hours.cover?(hour) }.first
  end
end
