# frozen_string_literal: true

# Buffer posts to TikTok for us. TikTok only lets audited apps post publicly and
# does not audit tools built for one team's own accounts; Buffer's app is audited.
module Buffer
  class Error < StandardError; end

  # Worth retrying: network trouble, 5xx responses, unclassified errors.
  class ApiError < Error; end

  # A request or posting limit was reached.
  class RateLimitError < Error; end

  # Buffer has the video or the post, but has not finished with it.
  class PendingError < Error; end

  # Will not succeed on a retry: a bad key, a disconnected channel, a rejected post.
  class PermanentError < Error; end
  class NotFoundError < PermanentError; end

  def self.api_key
    Rails.application.credentials.dig(:buffer, :api_key).presence
  end

  def self.configured?
    api_key.present?
  end
end
