# frozen_string_literal: true

class PushSubscriptionsController < ApplicationController
  # The browser re-subscribes with the same endpoint on every page load once
  # permission is granted, so this upserts rather than creating duplicates.
  def create
    subscription = PushSubscription.find_or_initialize_by(endpoint: push_subscription_params[:endpoint])
    subscription.user = Current.user
    subscription.update!(push_subscription_params)
    head :created
  rescue ActionController::ParameterMissing
    head :bad_request
  end

  def destroy
    PushSubscription.where(user: Current.user, endpoint: params[:endpoint]).destroy_all
    head :no_content
  end

  private

  def push_subscription_params
    params.require(:push_subscription).permit(:endpoint, :p256dh_key, :auth_key, :user_agent)
  end
end
