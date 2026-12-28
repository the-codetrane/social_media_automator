# frozen_string_literal: true

# Warns when a kind of media asset is close to running out.
#
# A raw count of available assets is useless here: the pool is in the hundreds
# while publishing runs under one post a day, so any fixed floor stays quiet
# for years. What actually runs out is a *type* — TikTok takes nothing but
# video, and a run of show promos burns through recent footage long before the
# photo library is touched. So runway is measured per media type, in days, at
# the rate that type has actually been consumed lately.
#
# Consumption is read off MediaAsset#published_at rather than off posts: a
# carousel burns ten assets in one post, and published_at is stamped on every
# asset a post used (see PlannedPost#mark_media_assets_published).
class InventoryWatchJob < ApplicationJob
  queue_as :default

  # Warn when a type has fewer than this many days of runway left.
  RUNWAY_FLOOR_DAYS = 14

  # How far back to measure the consumption rate. Long enough to survive a
  # quiet fortnight, short enough that a touring stretch raises the bar.
  LOOKBACK = 60.days

  # Do not warn about the same type again inside this window, unless its
  # runway has dropped a whole tier since the last warning.
  QUIET_PERIOD = 72.hours

  # Types worth tracking. Audio is left out: it is never posted on its own.
  TRACKED_TYPES = %w[image video].freeze

  def perform
    TRACKED_TYPES.each { |media_type| check(media_type) }
  end

  private

  def check(media_type)
    available = MediaAsset.available.where(media_type: media_type).count
    rate      = daily_consumption(media_type)

    # Nothing of this type has gone out in the lookback window, so there is no
    # rate to project and nothing to warn about.
    return if rate.zero?

    runway = (available / rate).floor
    return if runway >= RUNWAY_FLOOR_DAYS

    return unless should_notify?(media_type, runway)

    notify(media_type, available, runway)
    record_notification(media_type, runway)
  end

  # Assets of this type stamped as published inside the lookback window,
  # per day.
  #
  # @return [Float] assets consumed per day
  def daily_consumption(media_type)
    consumed = MediaAsset
      .where(media_type: media_type)
      .where(published_at: LOOKBACK.ago..)
      .count

    consumed / LOOKBACK.to_i.fdiv(1.day)
  end

  # Quiet unless the last warning has aged out, or the runway has fallen a
  # whole week below where it was when we last warned.
  def should_notify?(media_type, runway)
    last = AppSetting.get(setting_key(media_type))
    return true if last.blank?

    previous = JSON.parse(last)
    return true if Time.zone.parse(previous["at"]) < QUIET_PERIOD.ago
    return true if runway <= previous["runway"].to_i - 7

    false
  rescue JSON::ParserError, ArgumentError, TypeError
    true
  end

  def notify(media_type, available, runway)
    title = "#{media_type.capitalize} assets running low"
    body  = "#{available} #{media_type} #{"asset".pluralize(available)} left — about #{runway} " \
            "#{"day".pluralize(runway)} at the current rate."

    recipients.each do |user_id|
      NotifyUserJob.perform_later(user_id, title: title, body: body, url: "/media_assets")
    end

    Rails.logger.info("[InventoryWatchJob] #{media_type}: #{available} available, #{runway} days runway")
  end

  # Everyone who has registered a device. Media assets are not owned per user,
  # so the warning goes to whoever asked to hear about it.
  def recipients
    PushSubscription.distinct.pluck(:user_id)
  end

  def record_notification(media_type, runway)
    AppSetting.set(
      setting_key(media_type),
      { at: Time.current.iso8601, runway: runway }.to_json
    )
  end

  def setting_key(media_type)
    "inventory_watch.last_notified.#{media_type}"
  end
end
