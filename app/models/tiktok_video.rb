# frozen_string_literal: true

# A video on the band's TikTok account and its latest numbers, copied from Buffer
# every day by CollectTikTokMetricsJob.
class TikTokVideo < ApplicationRecord
  self.table_name = "tiktok_videos"

  # A video gets most of its views in its first days, so a newer one can't be
  # compared fairly with older ones yet.
  SETTLED_AFTER = 7.days

  scope :settled, -> { where(published_at: ..SETTLED_AFTER.ago) }

  # The post this app published it from, if it did.
  def planned_post
    PlannedPost.tiktok.find_by("json_extract(platform_payload, '$.buffer_post_id') = ?", buffer_post_id)
  end

  # In the shape PlannedPost#cached_insights holds for every platform.
  def insights
    {
      "permalink" => url,
      "metrics"   => {
        "views" => views, "reach" => reach, "likes" => likes, "comments" => comments, "shares" => shares,
        "average_seconds_watched" => average_seconds_watched
      }.compact
    }
  end
end
