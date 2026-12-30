# frozen_string_literal: true

module Buffer
  # Copies the numbers for every TikTok video Buffer has posted, including those
  # posted before this app used Buffer.
  class TikTokMetricsSync
    POSTS = <<~GRAPHQL
      query($organizationId: OrganizationId!, $channelId: ChannelId!, $after: String) {
        posts(first: 50, after: $after, input: {
          organizationId: $organizationId
          filter: { channelIds: [$channelId], status: [sent] }
          sort: [{ field: createdAt, direction: desc }]
        }) {
          pageInfo { hasNextPage endCursor }
          edges { node { id text sentAt externalLink metrics { type value } } }
        }
      }
    GRAPHQL

    def initialize(client = Client.new)
      @client = client
    end

    # @return [Integer] how many videos were saved
    def run
      channel = TikTokChannel.find(@client)
      cursor  = nil
      saved   = 0

      loop do
        page = @client.query(POSTS, organizationId: channel.organization_id, channelId: channel.id, after: cursor)["posts"]
        page["edges"].each { |edge| saved += 1 if save(edge["node"]) }
        return saved unless page.dig("pageInfo", "hasNextPage")

        cursor = page.dig("pageInfo", "endCursor")
      end
    end

    private

    def save(post)
      return if post["sentAt"].blank? || post["metrics"].nil?

      metrics = post["metrics"].to_h { |metric| [ metric["type"], metric["value"] ] }
      video   = TikTokVideo.find_or_initialize_by(buffer_post_id: post["id"])
      video.update!(
        caption:      post["text"],
        url:          post["externalLink"]&.split("?")&.first,
        published_at: post["sentAt"],
        views:        metrics["views"].to_i,
        likes:        metrics["reactions"].to_i,
        comments:     metrics["comments"].to_i,
        shares:       metrics["shares"].to_i,
        # Buffer sends 0 when TikTok didn't report these.
        reach:                   metrics["reach"].to_i.nonzero?,
        average_seconds_watched: metrics["averageTimeWatched"].to_f.nonzero?
      )
      video.planned_post&.update_column(:cached_insights, video.insights)
      video
    end
  end
end
