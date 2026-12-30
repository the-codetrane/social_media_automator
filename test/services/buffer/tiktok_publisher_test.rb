# frozen_string_literal: true

require "test_helper"

class Buffer::TikTokPublisherTest < ActiveSupport::TestCase
  # Stands in for Buffer, remembering assets and posts between calls.
  class FakeBuffer
    attr_accessor :channels, :asset_status, :create_result, :timeout_after_create, :hide_asset_ids
    attr_reader :posts, :uploads, :inputs

    def initialize
      @channels = [ { "id" => "yt", "service" => "youtube" }, { "id" => "tt", "service" => "tiktok" } ]
      @asset_status = "ready"
      @posts   = []
      @uploads = []
      @inputs  = []
    end

    def upload_from_url(url, filename:, organization_id:)
      @uploads << { url: url, filename: filename, organization_id: organization_id }
      { "id" => "asset#{@uploads.size}", "status" => asset_status }
    end

    def query(document, variables = {})
      case document
      when Buffer::TikTokPublisher::CHANNELS     then { "channels" => channels }
      when Buffer::TikTokPublisher::ASSETS       then { "assets" => edges([ { "id" => variables[:ids].first, "status" => asset_status } ]) }
      when Buffer::TikTokPublisher::RECENT_POSTS then { "posts" => edges(posts) }
      when Buffer::TikTokPublisher::CREATE_POST  then create(variables[:input])
      when Buffer::TikTokPublisher::POST
        { "post" => posts.find { |post| post["id"] == variables[:id] } || raise(Buffer::NotFoundError) }
      else { "account" => { "organizations" => [ { "id" => "org" } ] } }
      end
    end

    private

    def edges(nodes) = { "edges" => nodes.map { |node| { "node" => node } } }

    def create(input)
      @inputs << input
      return { "createPost" => create_result } if create_result

      post = { "id" => "post#{posts.size + 1}", "status" => "sending", "createdAt" => Time.current.iso8601,
               "text" => input[:text], "assets" => [ { "id" => (input[:assets][0][:video][:id] unless hide_asset_ids) } ] }
      posts << post
      raise Buffer::ApiError, "timeout" if timeout_after_create

      { "createPost" => { "__typename" => "PostActionSuccess", "post" => { "id" => post["id"] } } }
    end
  end

  setup do
    @buffer = FakeBuffer.new
    @post   = planned_posts(:due_tiktok_post)
    @post.user.update!(admin: true)
  end

  # Reloads each time, as each run of the job does.
  def publish = Buffer::TikTokPublisher.new(@buffer).publish(PlannedPost.find(@post.id))

  def publish_until_sending = assert_raises(Buffer::PendingError) { publish }

  test "sends a due post to the tiktok channel now, then records it once it is live" do
    publish_until_sending

    input = @buffer.inputs.sole
    assert_equal [ "tt", "Doors at 8.\n\n#blues", "automatic", "shareNow" ],
                 input.values_at(:channelId, :text, :schedulingType, :mode)
    assert_equal @post.media_asset.public_url, @buffer.uploads.sole[:url]
    assert_match(/\.mp4\z/, @buffer.uploads.sole[:filename])
    assert @post.reload.scheduled?
    assert @post.tiktok_in_progress?

    @buffer.posts.sole.merge!("status" => "sent", "externalLink" => "https://www.tiktok.com/@cainandcoband/video/753?utm_source=1")
    publish

    @post.reload
    assert @post.published?
    assert_equal "753", @post.external_post_id
    assert_equal({ "buffer_post_id" => "post1", "permalink" => "https://www.tiktok.com/@cainandcoband/video/753" }, @post.platform_payload)
    assert_equal 1, @buffer.inputs.size
  end

  test "a timeout after Buffer accepted the post does not post it twice" do
    @buffer.timeout_after_create = true
    assert_raises(Buffer::ApiError) { publish }

    @buffer.timeout_after_create = false
    publish_until_sending
    assert_equal 1, @buffer.posts.size
  end

  test "a timeout does not post twice when Buffer leaves out the asset id" do
    @buffer.hide_asset_ids = @buffer.timeout_after_create = true
    assert_raises(Buffer::ApiError) { publish }

    @buffer.timeout_after_create = false
    publish_until_sending
    assert_equal 1, @buffer.posts.size
  end

  test "an earlier post of the same video is not mistaken for this one" do
    @buffer.posts << { "id" => "old", "status" => "sent", "createdAt" => 1.day.ago.iso8601,
                       "text" => @post.caption_with_hashtags, "assets" => [ { "id" => nil } ] }
    @buffer.create_result = { "__typename" => "UnexpectedError", "message" => "Oops" }
    assert_raises(Buffer::ApiError) { publish }

    @buffer.create_result = nil
    publish_until_sending
    assert_equal 2, @buffer.posts.size
  end

  test "waits for a video that is still processing instead of uploading it again" do
    @buffer.asset_status = "processing"
    2.times { publish_until_sending }
    assert_empty @buffer.posts

    @buffer.asset_status = "ready"
    publish_until_sending
    assert_equal 1, @buffer.uploads.size
    assert_equal 1, @buffer.posts.size
  end

  test "a rejected post reports why, and publishing again makes a new one" do
    publish_until_sending
    @buffer.posts.sole.merge!("status" => "error", "error" => { "message" => "Video too long" })
    assert_match "Video too long", assert_raises(Buffer::PermanentError) { publish }.message

    publish_until_sending
    assert_equal 2, @buffer.posts.size
  end

  test "a swapped video starts over" do
    publish_until_sending
    @post.reload.update_columns(media_asset_id: @post.media_asset.dup.tap { |a| a.external_id = "swapped"; a.save! }.id)

    publish_until_sending
    assert_equal 2, @buffer.uploads.size
  end

  test "reports what Buffer refuses" do
    @buffer.create_result = { "__typename" => "InvalidInputError", "message" => "Too long" }
    assert_raises(Buffer::PermanentError) { publish }

    @buffer.create_result = { "__typename" => "LimitReachedError", "message" => "Daily limit" }
    assert_raises(Buffer::RateLimitError) { publish }
  end

  test "uploads nothing without one connected tiktok channel and an admin owner" do
    tiktok = { "id" => "tt", "service" => "tiktok" }
    [ [], [ tiktok, tiktok ], [ tiktok.merge("isDisconnected" => true) ] ].each do |channels|
      @buffer.channels = channels
      assert_raises(Buffer::PermanentError) { publish }
    end

    @buffer.channels = [ tiktok ]
    @post.user.update!(admin: false)
    assert_raises(Buffer::PermanentError) { publish }
    assert_empty @buffer.uploads
  end
end
