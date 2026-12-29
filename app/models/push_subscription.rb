# frozen_string_literal: true

# A browser push endpoint registered by one signed-in user, on one device.
#
# The endpoint is the identity: a browser hands back the same endpoint for the
# same device until the subscription is revoked, so re-subscribing updates the
# keys in place rather than piling up rows.
class PushSubscription < ApplicationRecord
  belongs_to :user

  validates :endpoint, :p256dh_key, :auth_key, presence: true
  validates :endpoint, uniqueness: true
end
