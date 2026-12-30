# frozen_string_literal: true

module Buffer
  # The band's TikTok account in Buffer.
  class TikTokChannel
    CHANNELS = <<~GRAPHQL
      query($organizationId: OrganizationId!) {
        channels(input: { organizationId: $organizationId }) { id service isDisconnected isLocked }
      }
    GRAPHQL

    attr_reader :id, :organization_id

    # @raise [Buffer::PermanentError] unless Buffer has exactly one TikTok channel
    def self.find(client)
      organizations = client.query("{ account { organizations { id } } }").dig("account", "organizations")
      channels = organizations.flat_map do |organization|
        client.query(CHANNELS, organizationId: organization["id"])["channels"]
          .select { |channel| channel["service"] == "tiktok" }
          .map { |channel| new(channel, organization["id"]) }
      end

      raise PermanentError, "Buffer has no TikTok channel. Connect it in Buffer, then publish again." if channels.empty?
      raise PermanentError, "Buffer has more than one TikTok channel, so it's unclear which to use." if channels.many?

      channels.first
    end

    def initialize(attributes, organization_id)
      @id              = attributes["id"]
      @organization_id = organization_id
      @usable          = !attributes["isDisconnected"] && !attributes["isLocked"]
    end

    # False when Buffer needs the account to be reconnected before it can post.
    def usable?
      @usable
    end
  end
end
