# frozen_string_literal: true

require "test_helper"

class CollectInsightsJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  INSIGHTS = {
    media_type: "VIDEO",
    permalink:  "https://www.instagram.com/p/abc123/",
    metrics:    { "reach" => 412, "likes" => 37 }
  }.freeze

  setup do
    @post = planned_posts(:published_post)
  end

  # Stubs whichever insights service the job should reach for.
  def stub_service(klass, result: INSIGHTS, calls: nil)
    klass.stub(:new, ->(_user) {
      svc = Object.new
      svc.define_singleton_method(:fetch) do |arg|
        calls << arg if calls
        result.is_a?(Exception) ? raise(result) : result
      end
      svc
    }) { yield }
  end

  test "caches Instagram insights on the post" do
    stub_service(Instagram::InsightsService) { CollectInsightsJob.perform_now(@post.id) }

    cached = @post.reload.cached_insights
    assert_equal 412, cached.dig("metrics", "reach")
    assert_equal "https://www.instagram.com/p/abc123/", cached["permalink"]
  end

  test "asks Instagram for the post by its platform ID" do
    calls = []
    stub_service(Instagram::InsightsService, calls: calls) { CollectInsightsJob.perform_now(@post.id) }

    assert_equal [ @post.external_post_id ], calls
  end

  # Facebook's service takes the post itself, not the ID — it needs the media
  # asset to work out which metric set to ask for.
  test "uses the Facebook service and hands it the post" do
    post = planned_posts(:facebook_draft_post)
    post.update!(status: :published, external_post_id: "fb_1", published_at: 1.day.ago)

    calls = []
    stub_service(Facebook::InsightsService, calls: calls) { CollectInsightsJob.perform_now(post.id) }

    assert_equal [ post ], calls
    assert_equal 412, post.reload.cached_insights.dig("metrics", "reach")
  end

  test "skips a post that has not been published" do
    draft = planned_posts(:draft_post)

    Instagram::InsightsService.stub(:new, ->(_) { flunk "should not have called the API" }) do
      CollectInsightsJob.perform_now(draft.id)
    end

    assert_nil draft.reload.cached_insights
  end

  test "skips a published post with no platform ID" do
    @post.update_columns(external_post_id: nil)

    Instagram::InsightsService.stub(:new, ->(_) { flunk "should not have called the API" }) do
      CollectInsightsJob.perform_now(@post.id)
    end

    assert_nil @post.reload.cached_insights
  end

  # YouTube and TikTok have their own analytics APIs and no service here.
  test "skips platforms with no insights service" do
    post = planned_posts(:youtube_draft_post)
    post.update!(status: :published, external_post_id: "yt_1", published_at: 1.day.ago)

    Instagram::InsightsService.stub(:new, ->(_) { flunk "should not have called the API" }) do
      CollectInsightsJob.perform_now(post.id)
    end

    assert_nil post.reload.cached_insights
  end

  # Metrics are a convenience: a post that published fine but cannot be read
  # back must not leave a failing job behind.
  test "gives up quietly on an unrecoverable platform error" do
    error = Instagram::TokenExpiredError.new("Token expired")

    assert_nothing_raised do
      stub_service(Instagram::InsightsService, result: error) { CollectInsightsJob.perform_now(@post.id) }
    end

    assert_nil @post.reload.cached_insights
  end

  test "retries when Meta rate-limits the request" do
    error = Instagram::RateLimitError.new("Too many calls")

    stub_service(Instagram::InsightsService, result: error) do
      assert_enqueued_with(job: CollectInsightsJob) { CollectInsightsJob.perform_now(@post.id) }
    end
  end
end
