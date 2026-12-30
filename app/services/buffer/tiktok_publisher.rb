# frozen_string_literal: true

module Buffer
  # Posts a planned post's video to TikTok through Buffer.
  #
  # Each call goes as far as it can without waiting, saves its progress on the
  # post and raises PendingError until TikTok has the video. The job calls it
  # again. Buffer usually needs 3 to 15 minutes, too long to hold a worker.
  #
  # Posting twice in public is the failure to avoid. A request to create the post
  # can time out after Buffer accepted it, so a retry first looks for that post.
  class TikTokPublisher
    # platform_payload key: media_asset_id, asset_id, submitted_at and post_id.
    STATE_KEY = "buffer"

    # Allowance for Buffer's clock differing from ours.
    CLOCK_SKEW = 2.minutes

    CHANNELS = <<~GRAPHQL
      query($organizationId: OrganizationId!) {
        channels(input: { organizationId: $organizationId }) { id service isDisconnected isLocked }
      }
    GRAPHQL

    ASSETS = <<~GRAPHQL
      query($organizationId: OrganizationId!, $ids: [AssetId!]!) {
        assets(input: { organizationId: $organizationId, ids: $ids }) { edges { node { id status } } }
      }
    GRAPHQL

    RECENT_POSTS = <<~GRAPHQL
      query($organizationId: OrganizationId!, $channelId: ChannelId!) {
        posts(first: 20, input: {
          organizationId: $organizationId
          filter: { channelIds: [$channelId] }
          sort: [{ field: createdAt, direction: desc }]
        }) { edges { node { id status createdAt text assets { id } } } }
      }
    GRAPHQL

    CREATE_POST = <<~GRAPHQL
      mutation($input: CreatePostInput!) {
        createPost(input: $input) {
          __typename
          ... on PostActionSuccess { post { id } }
          ... on MutationError { message }
        }
      }
    GRAPHQL

    POST = <<~GRAPHQL
      query($id: PostId!) {
        post(input: { id: $id }) { id status externalLink error { message } }
      }
    GRAPHQL

    REJECTIONS = %w[InvalidInputError NotFoundError UnauthorizedError].freeze

    def initialize(client = Client.new)
      @client = client
    end

    # @param planned_post [PlannedPost]
    # @raise [Buffer::PendingError] until the post is live; call again later
    # @raise [Buffer::Error]
    def publish(planned_post)
      @planned_post = planned_post
      ensure_publishable!

      submit unless state["post_id"]
      finish(fetch_post)
    end

    private

    # Everyone shares the band's one TikTok account and anyone can sign up, so
    # only admins may post to it.
    def ensure_publishable!
      raise PermanentError, "Only an admin's posts can be published to TikTok." unless @planned_post.user.admin?
      raise PermanentError, "TikTok only accepts videos." unless @planned_post.media_asset.video?
      raise PermanentError, "This video has no public URL for Buffer to fetch." unless @planned_post.media_asset.public_url?
    end

    def submit
      post_id = already_submitted_post_id
      unless post_id
        asset_id = ready_asset_id
        save_state("submitted_at" => state["submitted_at"] || Time.current.iso8601)
        post_id = create_post(asset_id)
      end
      save_state("post_id" => post_id)
    end

    def already_submitted_post_id
      return unless state["asset_id"] && state["submitted_at"]

      since = Time.zone.parse(state["submitted_at"]) - CLOCK_SKEW
      posts = nodes(@client.query(RECENT_POSTS, organizationId: organization_id, channelId: channel_id)["posts"])
      posts.find { |post|
        post["status"] != "error" && Time.zone.parse(post["createdAt"]) >= since && same_post?(post)
      }&.fetch("id")
    end

    # Buffer leaves the asset id out of some posts, so those are matched on caption.
    def same_post?(post)
      asset_ids = post["assets"].filter_map { |asset| asset["id"] }
      return asset_ids.include?(state["asset_id"]) if asset_ids.any?

      post["text"].to_s.squish == @planned_post.caption_with_hashtags.squish
    end

    # Buffer deletes assets that go unused for a week, so a saved one may be gone.
    def ready_asset_id
      channel_id # Check the channel before uploading anything.
      asset = saved_asset
      asset = upload if asset.nil? || asset["status"] == "failed"

      case asset["status"]
      when "ready"  then asset["id"]
      when "failed" then raise ApiError, "Buffer could not read the video."
      else raise PendingError, "Buffer is still processing the video."
      end
    end

    def saved_asset
      return unless state["asset_id"]

      nodes(@client.query(ASSETS, organizationId: organization_id, ids: [ state["asset_id"] ])["assets"]).first
    end

    def upload
      url   = @planned_post.media_asset.public_url.gsub(" ", "%20")
      name  = File.basename(URI.decode_uri_component(URI.parse(url).path))
      name += ".mp4" if File.extname(name).blank?

      @client.upload_from_url(url, filename: name, organization_id: organization_id).tap do |asset|
        save_state("asset_id" => asset["id"], "submitted_at" => nil)
      end
    end

    def create_post(asset_id)
      result = @client.query(CREATE_POST, input: {
        channelId:      channel_id,
        text:           @planned_post.caption_with_hashtags,
        schedulingType: "automatic",
        mode:           "shareNow",
        assets:         [ { video: { id: asset_id } } ]
      })["createPost"]

      case result["__typename"]
      when "PostActionSuccess" then result.dig("post", "id")
      when "LimitReachedError" then raise RateLimitError, "Buffer: #{result["message"]}"
      when *REJECTIONS         then raise PermanentError, "Buffer: #{result["message"]}"
      else                          raise ApiError, "Buffer: #{result["message"]}"
      end
    end

    def fetch_post
      @client.query(POST, id: state["post_id"])["post"]
    rescue NotFoundError
      save_state("post_id" => nil)
      raise PermanentError, "This post was deleted in Buffer. Check TikTok before publishing it again."
    end

    def finish(post)
      case post["status"]
      when "sent"
        record_published(post)
      when "error"
        save_state("post_id" => nil) # So that publishing again makes a new post.
        raise PermanentError, "TikTok rejected the post: #{post.dig("error", "message") || "no reason given"}"
      else
        raise PendingError, "Buffer hasn't confirmed this post yet. Publish again to check on it; it won't be posted twice."
      end
    end

    def record_published(post)
      # Without Buffer's tracking parameters.
      link = post["externalLink"]&.split("?")&.first

      @planned_post.update!(
        status:           :published,
        published_at:     Time.current,
        external_post_id: link.to_s[%r{/video/(\d+)}, 1] || post["id"],
        platform_payload: @planned_post.platform_payload.to_h
                            .except(STATE_KEY, "failure_reason", "failed_at")
                            .merge({ "buffer_post_id" => post["id"], "permalink" => link }.compact)
      )
    end

    def organization_id
      channel.fetch(:organization_id)
    end

    def channel_id
      channel.fetch(:id)
    end

    def channel
      @channel ||= begin
        organizations = @client.query("{ account { organizations { id } } }").dig("account", "organizations")
        channels = organizations.flat_map do |organization|
          @client.query(CHANNELS, organizationId: organization["id"])["channels"]
            .select { |channel| channel["service"] == "tiktok" }
            .map { |channel| channel.merge("organization_id" => organization["id"]) }
        end

        raise PermanentError, "Buffer has no TikTok channel. Connect it in Buffer, then publish again." if channels.empty?
        raise PermanentError, "Buffer has more than one TikTok channel, so it's unclear where to post." if channels.many?

        found = channels.first
        if found["isDisconnected"] || found["isLocked"]
          raise PermanentError, "Buffer has lost its TikTok connection. Reconnect it in Buffer, then publish again."
        end

        { id: found["id"], organization_id: found["organization_id"] }
      end
    end

    # Progress counts only for the video it was made with; it may have been swapped.
    def state
      saved = @planned_post.platform_payload.to_h[STATE_KEY].to_h
      saved["media_asset_id"] == @planned_post.media_asset_id ? saved : {}
    end

    # Skips validation: a post that is due has a scheduled_at in the past, which
    # is invalid.
    def save_state(changes)
      new_state = state.merge("media_asset_id" => @planned_post.media_asset_id).merge(changes).compact
      @planned_post.update_columns(
        platform_payload: @planned_post.platform_payload.to_h.merge(STATE_KEY => new_state),
        updated_at:       Time.current
      )
    end

    def nodes(connection)
      connection["edges"].map { |edge| edge["node"] }
    end
  end
end
