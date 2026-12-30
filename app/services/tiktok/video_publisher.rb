# frozen_string_literal: true

require "open-uri"
require "tempfile"

module TikTok
  # Sends a single video to the creator's TikTok inbox as a draft, via the
  # Content Posting API's upload endpoint and FILE_UPLOAD.
  #
  # Drafts rather than direct posts because TikTok only lets audited apps post
  # publicly, and does not audit tools built for one team's own accounts. The
  # creator finishes and posts the draft in the TikTok app.
  #
  # The flow is:
  #   1. Download the asset from its public URL to a local temp file
  #   2. POST /v2/post/publish/inbox/video/init/ with source_info
  #      → returns publish_id and a signed upload_url
  #   3. PUT the file to upload_url in sequential 5–64 MB chunks
  #   4. Poll /v2/post/publish/status/fetch/ until SEND_TO_USER_INBOX
  #
  # The endpoint accepts the video and nothing else: no caption, privacy level or
  # interaction settings. Those are chosen in TikTok, so the planned post page
  # offers the caption to copy.
  #
  # FILE_UPLOAD is used rather than PULL_FROM_URL because the latter requires
  # verifying ownership of the media host (DigitalOcean Spaces) with TikTok.
  #
  # Usage:
  #   publisher  = TikTok::VideoPublisher.new(user)
  #   publish_id = publisher.publish(planned_post)
  class VideoPublisher
    INIT_ENDPOINT   = "post/publish/inbox/video/init/"
    STATUS_ENDPOINT = "post/publish/status/fetch/"

    # How long to wait between status polling attempts.
    POLL_INTERVAL_SECONDS = 5
    # Total seconds before declaring a publish stuck.  TikTok quotes >2 minutes
    # of processing for a 4 GB upload, before moderation.
    POLL_TIMEOUT_SECONDS  = 600

    # TikTok's chunking rules: every chunk is at most 64 MB except the last, which
    # absorbs the remainder and may be slightly larger.  A transfer is capped at
    # 1000 chunks.
    MAX_CHUNK_SIZE  = 64 * 1024 * 1024
    MAX_CHUNK_COUNT = 1000

    # TikTok accepts nothing longer than 10 minutes. Some creators have a lower
    # limit, which TikTok checks when the draft is posted.
    MAX_DURATION_SECONDS = 600
    DEFAULT_CONTENT_TYPE = "video/mp4"
    UPLOAD_SCOPE         = "video.upload"

    # platform_payload key for an upload TikTok has but has not delivered yet.
    PENDING_KEY = "tiktok_pending_upload"

    TOO_MANY_DRAFTS         = "spam_risk_too_many_pending_share"
    TOO_MANY_DRAFTS_MESSAGE = "TikTok allows 5 unposted drafts in 24 hours. Post or delete some in the TikTok app, then send this again."

    # Terminal states returned by the status endpoint. A draft reaches
    # PUBLISH_COMPLETE once the creator posts it.
    SUCCESS_STATUSES = %w[PUBLISH_COMPLETE SEND_TO_USER_INBOX].freeze
    FAILED_STATUS    = "FAILED"

    # Error codes that mean an upload is gone, so a retry has to send it again.
    UPLOAD_LOST_CODES = [
      FAILED_STATUS, "invalid_publish_id", "token_not_authorized_for_specified_publish_id"
    ].freeze

    # @param user [User] must have TikTok OAuth credentials stored
    def initialize(user)
      @user   = user
      @client = TikTok::ApiClient.new(user)
    end

    # Send the planned post's video to TikTok as a draft.
    #
    # @param planned_post [PlannedPost]
    # @return [String] the TikTok publish_id
    # @raise [TikTok::PermanentError]     on unrecoverable configuration errors
    # @raise [TikTok::RateLimitError]     when the posting quota is exhausted
    # @raise [TikTok::PublishTimeoutError] when processing does not finish in time
    def publish(planned_post)
      asset   = planned_post.media_asset
      payload = planned_post.platform_payload.to_h

      validate_upload_scope!
      validate_video_asset!(asset)
      validate_duration!(asset)

      # A retry picks up the upload TikTok already has, instead of leaving a
      # second copy in the creator's inbox.
      publish_id = pending_publish_id(payload, asset)
      unless publish_id
        tempfile   = download(asset)
        publish_id = upload(planned_post, asset, tempfile)
      end

      status = wait_until_delivered!(publish_id)

      planned_post.update!(
        status:           :published,
        external_post_id: publish_id,
        published_at:     Time.current,
        platform_payload: payload.except(PENDING_KEY, "failure_reason", "failed_at").merge(
          "tiktok_publish_id" => publish_id,
          "publish_status"    => status["status"]
        )
      )

      publish_id
    rescue TikTok::Error => e
      remember_upload(planned_post, UPLOAD_LOST_CODES.include?(e.code) ? nil : publish_id)
      planned_post.mark_failed!(e.code == TOO_MANY_DRAFTS ? TOO_MANY_DRAFTS_MESSAGE : e.message)
      raise
    ensure
      tempfile&.close
      tempfile&.unlink
    end

    private

    # ------------------------------------------------------------------
    # Validation
    # ------------------------------------------------------------------

    # PlannedPost validates this too, but a post created before that validation
    # existed — or one whose asset was swapped — can still reach here.  It is a
    # PermanentError rather than an ArgumentError so the publish job marks the
    # post failed instead of letting the job crash with nothing recorded.
    def validate_video_asset!(asset)
      unless asset.video?
        raise TikTok::PermanentError,
              "TikTok::VideoPublisher requires a video MediaAsset " \
              "(got media_type=#{asset.media_type} for MediaAsset##{asset.id})"
      end

      unless asset.public_url?
        raise TikTok::PermanentError,
              "MediaAsset #{asset.id} has no public URL. " \
              "Attach a file via ActiveStorage or set raw_metadata[\"public_url\"]."
      end
    end

    # Accounts connected before drafts were supported never granted this scope.
    def validate_upload_scope!
      return if @user.tiktok_can_upload?

      raise TikTok::TokenExpiredError, "TikTok needs permission to receive drafts. Reconnect it in Admin, then send this again."
    end

    def validate_duration!(asset)
      return if asset.duration_seconds.blank? || asset.duration_seconds <= MAX_DURATION_SECONDS

      raise TikTok::PermanentError,
            "This video is #{asset.duration_seconds.round}s long, but TikTok only accepts videos up to #{MAX_DURATION_SECONDS}s."
    end

    # ------------------------------------------------------------------
    # Chunking
    # ------------------------------------------------------------------

    # Work out the chunk_size / total_chunk_count pair TikTok expects.
    #
    # Files up to 64 MB go up whole. TikTok requires anything larger to be split,
    # so it is divided evenly into as few chunks as fit under the maximum, with
    # the final one absorbing the remainder of the division.
    #
    # @param size [Integer] file size in bytes
    # @return [Hash] { chunk_size:, total_chunk_count: }
    def chunk_plan(size)
      raise TikTok::UploadError, "Video file is empty" if size.to_i <= 0

      total = size.ceildiv(MAX_CHUNK_SIZE)

      if total > MAX_CHUNK_COUNT
        raise TikTok::UploadError,
              "Video is too large to upload: #{size} bytes needs #{total} chunks " \
              "(TikTok allows at most #{MAX_CHUNK_COUNT})."
      end

      { chunk_size: size / total, total_chunk_count: total }
    end

    # ------------------------------------------------------------------
    # TikTok API calls
    # ------------------------------------------------------------------

    # @return [String] the publish_id of the uploaded video
    def upload(planned_post, asset, tempfile)
      size = tempfile.size
      plan = chunk_plan(size)
      init = initialize_upload(planned_post, size, plan)

      publish_id = init["publish_id"].presence ||
        raise(TikTok::ApiError, "TikTok returned no publish_id: #{init.inspect}")
      upload_url = init["upload_url"].presence ||
        raise(TikTok::ApiError, "TikTok returned no upload_url: #{init.inspect}")

      upload_chunks!(tempfile, upload_url, asset, size, plan)
      publish_id
    end

    def initialize_upload(planned_post, size, plan)
      body = {
        source_info: {
          source:            "FILE_UPLOAD",
          video_size:        size,
          chunk_size:        plan[:chunk_size],
          total_chunk_count: plan[:total_chunk_count]
        }
      }

      Rails.logger.debug(
        "[TikTok::VideoPublisher] Initialising upload for PlannedPost##{planned_post.id} " \
        "(#{size} bytes in #{plan[:total_chunk_count]} chunk(s))"
      )

      result = @client.post(INIT_ENDPOINT, body)
      result["data"] || {}
    end

    def upload_chunks!(tempfile, upload_url, asset, size, plan)
      chunk_size   = plan[:chunk_size]
      total        = plan[:total_chunk_count]
      content_type = asset.mime_type.presence || DEFAULT_CONTENT_TYPE

      tempfile.rewind

      total.times do |index|
        first_byte = index * chunk_size
        last_byte  = index == total - 1 ? size - 1 : first_byte + chunk_size - 1
        length     = last_byte - first_byte + 1

        bytes = tempfile.read(length)
        raise TikTok::UploadError, "Unexpected end of file at byte #{first_byte}" if bytes.nil?

        Rails.logger.debug(
          "[TikTok::VideoPublisher] Uploading chunk #{index + 1}/#{total} " \
          "(bytes #{first_byte}-#{last_byte}/#{size})"
        )

        @client.upload_chunk(
          upload_url, bytes,
          content_type: content_type,
          first_byte:   first_byte,
          last_byte:    last_byte,
          total_bytes:  size
        )
      end
    end

    # Poll POST /post/publish/status/fetch/ until the publish reaches a
    # terminal state or the timeout elapses.
    #
    # @return [Hash] the final status payload
    def wait_until_delivered!(publish_id, timeout: POLL_TIMEOUT_SECONDS)
      deadline = Time.current + timeout.seconds

      loop do
        result = @client.post(STATUS_ENDPOINT, publish_id: publish_id)
        data   = result["data"] || {}
        status = data["status"]

        if SUCCESS_STATUSES.include?(status)
          Rails.logger.debug("[TikTok::VideoPublisher] Publish #{publish_id} reached #{status}.")
          return data
        end

        if status == FAILED_STATUS
          raise TikTok::ApiError.new(
            "TikTok publish #{publish_id} failed: #{data['fail_reason'] || 'unknown reason'}",
            code: FAILED_STATUS
          )
        end

        Rails.logger.debug(
          "[TikTok::VideoPublisher] Publish #{publish_id} status: #{status}. " \
          "Retrying in #{POLL_INTERVAL_SECONDS}s…"
        )

        if Time.current >= deadline
          raise TikTok::PublishTimeoutError,
                "TikTok publish #{publish_id} did not complete within #{timeout}s (last status: #{status})"
        end

        sleep POLL_INTERVAL_SECONDS
      end
    end

    # ------------------------------------------------------------------
    # Helpers
    # ------------------------------------------------------------------

    # Only for the same video: the post's asset may have been swapped since.
    def pending_publish_id(payload, asset)
      pending = payload[PENDING_KEY]
      pending["publish_id"] if pending.is_a?(Hash) && pending["media_asset_id"] == asset.id
    end

    # Assigns only; mark_failed! saves.
    def remember_upload(planned_post, publish_id)
      payload = planned_post.platform_payload.to_h.except(PENDING_KEY)
      if publish_id
        payload[PENDING_KEY] = { "publish_id" => publish_id, "media_asset_id" => planned_post.media_asset_id }
      end
      planned_post.platform_payload = payload
    end

    def download(asset)
      ext = asset.file.attached? ? File.extname(asset.file.filename.to_s) : ""
      ext = ".mp4" if ext.blank?

      tempfile = Tempfile.new([ "tiktok_upload", ext ], binmode: true)

      Rails.logger.debug("[TikTok::VideoPublisher] Downloading MediaAsset##{asset.id} from #{asset.public_url}")
      URI.open(asset.public_url, "rb") { |src| IO.copy_stream(src, tempfile) }
      tempfile.rewind

      tempfile
    end
  end
end
