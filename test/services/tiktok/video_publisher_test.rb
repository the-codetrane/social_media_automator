# frozen_string_literal: true

require "test_helper"

module TikTok
  class VideoPublisherTest < ActiveSupport::TestCase
    # -------------------------------------------------------------------------
    # Setup
    # -------------------------------------------------------------------------

    def setup
      @user        = users(:one)
      @publisher   = TikTok::VideoPublisher.new(@user)
      @video_asset = media_assets(:sample_video)       # 30.5s, video/mp4
      @long_asset  = media_assets(:sample_long_video)  # 120.0s
      @image_asset = media_assets(:sample_image)
    end

    # A stand-in for TikTok::ApiClient that records what the publisher sent.
    #
    # @param statuses [Array<String>] status values returned by successive
    #   status/fetch calls; the last one repeats once exhausted.
    class FakeClient
      attr_reader :init_body, :chunks, :status_calls

      def initialize(publish_id:, upload_url:, statuses:, post_ids:, init_error: nil)
        @publish_id   = publish_id
        @upload_url   = upload_url
        @statuses     = statuses.dup
        @post_ids     = post_ids
        @init_error   = init_error
        @chunks       = []
        @status_calls = 0
      end

      def post(path, body = {})
        case path
        when TikTok::VideoPublisher::INIT_ENDPOINT
          raise @init_error if @init_error
          @init_body = body
          { "data" => { "publish_id" => @publish_id, "upload_url" => @upload_url } }
        when TikTok::VideoPublisher::STATUS_ENDPOINT
          @status_calls += 1
          status = @statuses.size > 1 ? @statuses.shift : @statuses.first
          {
            "data" => {
              "status"                      => status,
              "publicaly_available_post_id" => @post_ids,
              "fail_reason"                 => status == "FAILED" ? "video_format_check_failed" : nil
            }.compact
          }
        else
          raise "unexpected path #{path}"
        end
      end

      def upload_chunk(upload_url, bytes, content_type:, first_byte:, last_byte:, total_bytes:)
        @chunks << {
          upload_url: upload_url, size: bytes.bytesize, content_type: content_type,
          first_byte: first_byte, last_byte: last_byte, total_bytes: total_bytes
        }
        last_byte == total_bytes - 1 ? 201 : 206
      end
    end

    # Wire up the publisher with a fake client and a fake download, then run the block.  Yields the FakeClient.
    def with_stubs(publish_id: "v_pub_file~v2.001",
                   upload_url: "https://upload.tiktokapis.com/upload/001",
                   statuses: [ "SEND_TO_USER_INBOX" ], post_ids: [ "7123456789" ],
                   bytes: "fake video bytes", init_error: nil)
      client = FakeClient.new(publish_id:, upload_url:, statuses:, post_ids:, init_error:)
      @publisher.instance_variable_set(:@client, client)

      URI.stub(:open, ->(_url, _mode, &blk) { blk.call(StringIO.new(bytes)) }) do
        @publisher.stub(:sleep, nil) do
          yield client
        end
      end
    end

    def new_tiktok_post(asset: @video_asset, caption: "Live from the studio", hashtags: "#blues", platform_payload: nil)
      PlannedPost.create!(
        user:             @user,
        media_asset:      asset,
        platform:         :tiktok,
        status:           :draft,
        scheduled_at:     nil,
        caption:          caption,
        hashtags:         hashtags,
        platform_payload: platform_payload
      )
    end

    # -------------------------------------------------------------------------
    # #publish — happy path
    # -------------------------------------------------------------------------

    test "publish initialises, uploads and marks the post published" do
      post = new_tiktok_post

      result = with_stubs { @publisher.publish(post) }

      assert_equal "v_pub_file~v2.001", result

      post.reload
      assert post.published?
      assert_equal "v_pub_file~v2.001", post.external_post_id
      assert_not_nil post.published_at
      assert_equal "v_pub_file~v2.001", post.platform_payload["tiktok_publish_id"]
      assert_equal "SEND_TO_USER_INBOX", post.platform_payload["publish_status"]
      assert post.tiktok_draft_sent?
    end

    test "publish sends a FILE_UPLOAD source_info matching the downloaded file" do
      post  = new_tiktok_post
      bytes = "x" * 1024

      client = nil
      with_stubs(bytes: bytes) { |c| client = c; @publisher.publish(post) }

      source = client.init_body[:source_info]
      assert_equal "FILE_UPLOAD", source[:source]
      assert_equal 1024, source[:video_size]
      assert_equal 1024, source[:chunk_size]
      assert_equal 1,    source[:total_chunk_count]
      assert_equal [ :source_info ], client.init_body.keys, "the draft endpoint takes nothing but the video"
    end

    test "publish preserves existing platform_payload keys" do
      post = new_tiktok_post(platform_payload: { "source" => "chat" })

      with_stubs { @publisher.publish(post) }

      assert_equal "chat", post.reload.platform_payload["source"]
    end

    # -------------------------------------------------------------------------
    # Chunking
    # -------------------------------------------------------------------------

    test "chunk_plan uploads a sub-5MB file as a single whole-file chunk" do
      plan = @publisher.send(:chunk_plan, 1_000_000)
      assert_equal({ chunk_size: 1_000_000, total_chunk_count: 1 }, plan)
    end

    test "chunk_plan uploads a file between the min and max chunk size as one chunk" do
      size = 40 * 1024 * 1024
      plan = @publisher.send(:chunk_plan, size)
      assert_equal({ chunk_size: size, total_chunk_count: 1 }, plan)
    end

    test "chunk_plan splits everything over 64MB within TikTok's limits" do
      mb = 1024 * 1024
      [ 64 * mb + 1, 100 * mb, 128 * mb, 200 * mb + 7 ].each do |size|
        plan  = @publisher.send(:chunk_plan, size)
        chunk = plan[:chunk_size]
        total = plan[:total_chunk_count]

        assert_operator total, :>, 1, "#{size} bytes must be split"
        assert_equal size / chunk, total, "TikTok requires the count to be size / chunk_size rounded down"
        assert_includes (5 * mb)..(64 * mb), chunk
        assert_operator size - (total - 1) * chunk, :<=, 128 * mb
      end
    end

    test "chunk_plan rejects a file needing more than 1000 chunks" do
      too_big = (TikTok::VideoPublisher::MAX_CHUNK_SIZE * TikTok::VideoPublisher::MAX_CHUNK_COUNT) + TikTok::VideoPublisher::MAX_CHUNK_SIZE
      assert_raises(TikTok::UploadError) { @publisher.send(:chunk_plan, too_big) }
    end

    test "chunk_plan rejects an empty file" do
      assert_raises(TikTok::UploadError) { @publisher.send(:chunk_plan, 0) }
    end

    test "publish uploads sequential chunks covering the whole file" do
      post = new_tiktok_post
      size = 150 * 1024 * 1024

      client = nil
      with_stubs(bytes: "y" * size) { |c| client = c; @publisher.publish(post) }

      assert_equal 3, client.chunks.size
      assert_equal 0, client.chunks.first[:first_byte]
      assert_equal size - 1, client.chunks.last[:last_byte]
      assert_equal size, client.chunks.sum { |c| c[:size] }
      client.chunks.each_cons(2) { |a, b| assert_equal a[:last_byte] + 1, b[:first_byte] }
      assert client.chunks.all? { |c| c[:total_bytes] == size }
      assert client.chunks.all? { |c| c[:content_type] == "video/mp4" }
    end

    # -------------------------------------------------------------------------
    # Permission and duration
    # -------------------------------------------------------------------------

    test "publish asks to reconnect when the account never granted draft uploads" do
      @user.update!(tiktok_scope: "user.info.basic,video.publish")
      post = new_tiktok_post

      with_stubs do |client|
        assert_raises(TikTok::TokenExpiredError) { @publisher.publish(post) }
        assert_nil client.init_body
      end
      assert_match(/Reconnect it in Admin/, post.reload.failure_reason)
    end

    test "publish rejects a video over TikTok's 10 minute limit" do
      @long_asset.update!(duration_seconds: 601)
      post = new_tiktok_post(asset: @long_asset)

      with_stubs { assert_raises(TikTok::PermanentError) { @publisher.publish(post) } }
      assert_match(/up to 600s/, post.reload.failure_reason)
    end

    test "publish explains the unposted drafts limit" do
      post  = new_tiktok_post
      error = TikTok.error_class_for("spam_risk_too_many_pending_share").new("nope", code: "spam_risk_too_many_pending_share")

      with_stubs(init_error: error) { assert_raises(TikTok::RateLimitError) { @publisher.publish(post) } }
      assert_match(/5 unposted drafts/, post.reload.failure_reason)
    end

    # Upload the post, then fail with the given error while waiting on TikTok.
    def interrupt_after_upload(post, error)
      with_stubs do
        @publisher.stub(:wait_until_delivered!, ->(_) { raise error }) do
          assert_raises(error.class) { @publisher.publish(post) }
        end
      end
      assert post.reload.failed?
    end

    test "a retry after a TikTok outage also resumes the same upload" do
      post = new_tiktok_post
      interrupt_after_upload(post, TikTok::ApiError.new("HTTP 503"))

      with_stubs { |client| @publisher.publish(post); assert_empty client.chunks }
    end

    test "a retry sends the video again when TikTok rejected or lost the upload" do
      post = new_tiktok_post
      with_stubs(statuses: [ "FAILED" ]) { assert_raises(TikTok::ApiError) { @publisher.publish(post) } }
      with_stubs { |client| @publisher.publish(post.reload); assert_equal 1, client.chunks.size }

      lost = new_tiktok_post
      interrupt_after_upload(lost, TikTok::ApiError.new("gone", code: "invalid_publish_id"))
      with_stubs { |client| @publisher.publish(lost); assert_equal 1, client.chunks.size }
    end

    test "a retry sends the new video when the asset was swapped" do
      post = new_tiktok_post
      interrupt_after_upload(post, TikTok::PublishTimeoutError.new("slow"))
      post.update!(media_asset: @long_asset)

      with_stubs { |client| @publisher.publish(post); assert_equal 1, client.chunks.size }
    end

    test "a retry after a timeout resumes the same upload instead of sending it twice" do
      post = new_tiktok_post
      interrupt_after_upload(post, TikTok::PublishTimeoutError.new("slow"))

      with_stubs do |client|
        assert_equal "v_pub_file~v2.001", @publisher.publish(post)
        assert_nil client.init_body
        assert_empty client.chunks
      end

      post.reload
      assert post.published?
      assert_nil post.failure_reason
      assert_nil post.platform_payload[TikTok::VideoPublisher::PENDING_KEY]
    end

    # -------------------------------------------------------------------------
    # Status polling
    # -------------------------------------------------------------------------

    test "publish polls until the draft reaches the inbox" do
      post = new_tiktok_post

      client = nil
      with_stubs(statuses: %w[PROCESSING_UPLOAD PROCESSING_UPLOAD SEND_TO_USER_INBOX]) do |c|
        client = c
        @publisher.publish(post)
      end

      assert_equal 3, client.status_calls
      assert post.reload.published?
    end

    test "publish accepts a draft the creator has already posted" do
      post = new_tiktok_post

      with_stubs(statuses: [ "PUBLISH_COMPLETE" ]) { @publisher.publish(post) }

      assert post.reload.published?
      assert_not post.tiktok_draft_sent?
    end

    test "publish raises and fails the post when TikTok reports FAILED" do
      post = new_tiktok_post

      with_stubs(statuses: [ "FAILED" ]) do
        error = assert_raises(TikTok::ApiError) { @publisher.publish(post) }
        assert_match(/video_format_check_failed/, error.message)
      end

      assert post.reload.failed?
    end

    test "wait_until_delivered! raises PublishTimeoutError when processing never finishes" do
      client = FakeClient.new(publish_id: "v_pub_001", upload_url: "https://upload.example/1",
                              statuses: [ "PROCESSING_UPLOAD" ], post_ids: nil)
      @publisher.instance_variable_set(:@client, client)

      travel_to Time.current
      # Each poll's sleep advances the clock, so the deadline arrives without waiting.
      @publisher.stub(:sleep, ->(seconds) { travel_to Time.current + seconds }) do
        assert_raises(TikTok::PublishTimeoutError) do
          @publisher.send(:wait_until_delivered!, "v_pub_001", timeout: 10)
        end
      end

      assert_operator client.status_calls, :>, 1, "expected more than one poll before timing out"
    end

    # -------------------------------------------------------------------------
    # Validation and error handling
    # -------------------------------------------------------------------------

    # PlannedPost blocks this at save time, so reaching the publisher means the
    # post predates that validation or had its asset swapped. It must fail the
    # post rather than crash the job, hence PermanentError over ArgumentError.
    test "publish rejects a non-video asset as a permanent failure" do
      post = new_tiktok_post(asset: @video_asset)
      post.update_column(:media_asset_id, @image_asset.id)
      post.reload

      with_stubs do
        error = assert_raises(TikTok::PermanentError) { @publisher.publish(post) }
        assert_match(/requires a video MediaAsset/, error.message)
      end

      assert post.reload.failed?
    end

    test "publish raises PermanentError when the asset has no public URL" do
      asset = media_assets(:sample_image_no_url)
      asset.update!(media_type: :video, mime_type: "video/mp4")
      post  = new_tiktok_post(asset: asset)  # valid: media_type is now :video

      with_stubs do
        assert_raises(TikTok::PermanentError) { @publisher.publish(post) }
      end

      assert post.reload.failed?
    end

    test "publish marks the post failed and re-raises when init is rejected" do
      post = new_tiktok_post

      with_stubs(init_error: TikTok::RateLimitError.new("quota exhausted", code: "spam_risk_too_many_posts")) do
        assert_raises(TikTok::RateLimitError) { @publisher.publish(post) }
      end

      assert post.reload.failed?
    end

    test "publish raises ApiError when TikTok returns no publish_id" do
      post = new_tiktok_post

      with_stubs(publish_id: nil) do
        assert_raises(TikTok::ApiError) { @publisher.publish(post) }
      end

      assert post.reload.failed?
    end

    test "publish raises ApiError when TikTok returns no upload_url" do
      post = new_tiktok_post

      with_stubs(upload_url: nil) do
        assert_raises(TikTok::ApiError) { @publisher.publish(post) }
      end

      assert post.reload.failed?
    end
  end
end
