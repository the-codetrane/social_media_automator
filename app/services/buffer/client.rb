# frozen_string_literal: true

module Buffer
  # Buffer's GraphQL API, and the separate service that takes in media.
  # https://developers.buffer.com
  class Client
    API_URL     = "https://api.buffer.com"
    UPLOADS_URL = "https://uploads.buffer.com"

    # Seconds Buffer may hold an upload request open while it fetches the file.
    UPLOAD_WAIT = 30

    ERROR_CLASSES = {
      "UNAUTHORIZED"        => PermanentError,
      "FORBIDDEN"           => PermanentError,
      "NOT_FOUND"           => NotFoundError,
      "RATE_LIMIT_EXCEEDED" => RateLimitError
    }.freeze

    # @return [Hash] the response's "data"
    def query(document, variables = {})
      body  = request(API_URL, "/", { query: document, variables: variables })
      error = body["errors"]&.first
      return body.fetch("data") { raise ApiError, "Buffer returned no data" } unless error

      raise ERROR_CLASSES.fetch(error.dig("extensions", "code"), ApiError), "Buffer: #{error["message"]}"
    end

    # Have Buffer fetch a file from a public URL.
    #
    # @return [Hash] the asset's "id" and "status" (ready, processing or failed)
    def upload_from_url(url, filename:, organization_id:)
      request(UPLOADS_URL, "/uploads/url",
        { url: url, metadata: { filename: filename, organizationId: organization_id } },
        "Prefer" => "wait=#{UPLOAD_WAIT}")
    end

    private

    def request(host, path, payload, headers = {})
      response = connection(host).post(path, payload, headers)
      body     = response.body.is_a?(Hash) ? response.body : {}
      return body if response.success?

      message = "Buffer (HTTP #{response.status}): #{body["error"] || body["message"] || "request failed"}"
      raise RateLimitError, message if response.status == 429
      raise ApiError, message if response.status >= 500
      raise PermanentError, message
    rescue Faraday::Error => e
      raise ApiError, "Could not reach Buffer: #{e.message}"
    end

    def connection(host)
      key = Buffer.api_key or
        raise PermanentError, "No Buffer API key. Add it with bin/rails credentials:edit under buffer:api_key."

      Faraday.new(host, request: { open_timeout: 10, timeout: UPLOAD_WAIT + 30 }) do |f|
        f.request :authorization, "Bearer", key
        f.request :json
        f.response :json
      end
    end
  end
end
