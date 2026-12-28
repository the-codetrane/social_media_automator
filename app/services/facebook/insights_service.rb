# frozen_string_literal: true

module Facebook
  # Reads a Page post's metrics from the Graph API.
  #
  # Meta retires Page Insights metrics on its own schedule and applies the
  # retirement to *every* API version at once, not just new ones — the whole
  # post_impressions family went that way in November 2025. A request that
  # names even one retired metric fails whole, with error code 100 and no
  # indication of which name was the bad one, so a hard-coded list quietly
  # takes the entire Facebook side of the Insights page down the next time
  # Meta deprecates something.
  #
  # So the list here is a set of *candidates*. The first time a request is
  # rejected, the service probes each candidate on its own, keeps the ones the
  # API still answers, and caches that set in app_settings. Later calls use the
  # cached set, and a rejection re-probes. The probe costs one call per metric,
  # once per media type, and nothing after that.
  class InsightsService
    # Metrics we would like, if Meta still serves them. Retired names are
    # pruned by the probe rather than being removed here by hand.
    REACH_METRICS = %w[
      post_total_media_view_unique
      post_media_view
    ].freeze

    ENGAGEMENT_METRICS = %w[
      post_clicks
      post_reactions_by_type_total
      post_reactions_like_total post_reactions_love_total
      post_reactions_wow_total post_reactions_haha_total
      post_reactions_sorry_total post_reactions_anger_total
    ].freeze

    VIDEO_ONLY_METRICS = %w[
      post_video_views post_video_views_unique
      post_video_avg_time_watched post_video_view_time
    ].freeze

    FEED_METRICS  = (REACH_METRICS + ENGAGEMENT_METRICS).freeze
    VIDEO_METRICS = (FEED_METRICS + VIDEO_ONLY_METRICS).freeze

    METRIC_LABELS = {
      "post_total_media_view_unique" => "Reach",
      "post_media_view"              => "Views",
      "post_clicks"                  => "Post Clicks",
      "post_reactions_like_total"    => "Likes",
      "post_reactions_love_total"    => "Love",
      "post_reactions_wow_total"     => "Wow",
      "post_reactions_haha_total"    => "Haha",
      "post_reactions_sorry_total"   => "Sorry",
      "post_reactions_anger_total"   => "Angry",
      "post_video_views"             => "Video Views (3s+)",
      "post_video_views_unique"      => "Unique Video Views",
      "post_video_avg_time_watched"  => "Avg Watch Time",
      "post_video_view_time"         => "Total View Time"
    }.freeze

    REACTION_KEYS = %w[
      post_reactions_like_total post_reactions_love_total
      post_reactions_wow_total post_reactions_haha_total
      post_reactions_sorry_total post_reactions_anger_total
    ].freeze

    # Headline metrics the show page leads with, best first. The view takes the
    # first few that came back, so a retired name simply falls through.
    HEADLINE_KEYS = %w[post_total_media_view_unique post_media_view post_clicks].freeze

    # Meta's "that is not a metric" response.
    INVALID_METRIC_CODE = 100

    def initialize(user)
      @user    = user
      @page_id = user.instagram_page_id.presence ||
        raise(Instagram::ApiError, "User #{user.id} has no Facebook page_id set")
    end

    def fetch(post)
      page_token = fetch_page_access_token
      client     = Instagram::ApiClient.new(@user, access_token: page_token)
      media_type = infer_media_type(post)

      data      = fetch_insights(client, post, media_type)
      post_info = client.get(post.external_post_id, fields: "permalink_url,created_time")

      {
        media_type: media_type,
        permalink:  post_info["permalink_url"],
        timestamp:  post_info["created_time"],
        metrics:    parse_metrics(data)
      }
    end

    private

    # Ask for the known-good set; if Meta rejects it, work out what it will
    # still answer and try once more.
    def fetch_insights(client, post, media_type)
      metrics = usable_metrics(client, post, media_type)
      raise Instagram::ApiError, "No Facebook insights metrics are currently available" if metrics.empty?

      request_insights(client, post, metrics)
    rescue Instagram::ApiError => e
      raise unless invalid_metric_error?(e)

      metrics = probe_metrics(client, post, candidates_for(media_type))
      cache_metrics(media_type, metrics)
      raise Instagram::ApiError, "No Facebook insights metrics are currently available" if metrics.empty?

      request_insights(client, post, metrics)
    end

    def request_insights(client, post, metrics)
      response = client.get(
        "#{post.external_post_id}/insights",
        metric: metrics.join(","),
        period: "lifetime"
      )
      response["data"] || []
    end

    def usable_metrics(client, post, media_type)
      cached = read_cached_metrics(media_type)
      return cached if cached.present?

      candidates_for(media_type)
    end

    # One call per candidate. Slow, but it runs once per media type and the
    # result is cached, and it is the only way to find out which name Meta
    # objects to — the error names none of them.
    def probe_metrics(client, post, candidates)
      candidates.select do |metric|
        client.get("#{post.external_post_id}/insights", metric: metric, period: "lifetime")
        true
      rescue Instagram::ApiError => e
        raise unless invalid_metric_error?(e)

        Rails.logger.info("[Facebook::InsightsService] Dropping retired metric '#{metric}'")
        false
      end
    end

    def invalid_metric_error?(error)
      error.code.to_i == INVALID_METRIC_CODE && error.message.to_s.match?(/insights metric/i)
    end

    def candidates_for(media_type)
      media_type == "VIDEO" ? VIDEO_METRICS : FEED_METRICS
    end

    def read_cached_metrics(media_type)
      raw = AppSetting.get(cache_key(media_type))
      return nil if raw.blank?

      JSON.parse(raw)
    rescue JSON::ParserError
      nil
    end

    def cache_metrics(media_type, metrics)
      AppSetting.set(cache_key(media_type), metrics.to_json)
    end

    # Keyed by Graph version: a version bump can change what is served, and a
    # stale set from the previous version would just fail again.
    def cache_key(media_type)
      "facebook_insights.metrics.#{Instagram::ApiClient::GRAPH_VERSION}.#{media_type.downcase}"
    end

    def infer_media_type(post)
      return "VIDEO" if post.media_asset&.video?
      return "PHOTO" if post.media_asset&.image?
      "FEED"
    end

    def fetch_page_access_token
      result = Instagram::ApiClient.new(@user).get(@page_id, fields: "access_token")
      token  = result["access_token"]
      raise Instagram::ApiError, "Could not retrieve Page access token for page #{@page_id}" if token.blank?
      token
    end

    # post_reactions_by_type_total arrives as a hash keyed by reaction name;
    # it is spread into the per-reaction keys the views already read, so the
    # charts work whichever form Meta is serving.
    #
    # Both forms can come back in one response. Merging the spread under the
    # directly reported metrics makes the per-type numbers win, rather than
    # leaving it to the order Meta happened to list them in.
    def parse_metrics(data)
      direct    = {}
      from_hash = {}

      data.each do |metric|
        value = metric.dig("values", 0, "value") ||
                metric.dig("total_value", "value") ||
                0

        if metric["name"] == "post_reactions_by_type_total" && value.is_a?(Hash)
          value.each { |reaction, count| from_hash["post_reactions_#{reaction}_total"] = count }
        else
          direct[metric["name"]] = value
        end
      end

      from_hash.merge(direct)
    end
  end
end
