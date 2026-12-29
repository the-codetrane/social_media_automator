# frozen_string_literal: true

require "test_helper"

module Facebook
  class InsightsServiceTest < ActiveSupport::TestCase
    setup do
      @user    = users(:admin)
      @post    = planned_posts(:published_post)
      @service = Facebook::InsightsService.new(@user)
      AppSetting.delete_all
    end

    # A fake Graph client. `retired` are metric names that answer with Meta's
    # "not a valid insights metric" error, the way a deprecated name does.
    class FakeClient
      attr_reader :calls

      def initialize(retired: [], values: {})
        @retired = retired
        @values  = values
        @calls   = []
      end

      def get(path, params = {})
        @calls << [ path, params ]

        return { "access_token" => "page-token" } if params[:fields] == "access_token"
        return { "permalink_url" => "https://facebook.com/p/1", "created_time" => "2026-12-01T00:00:00+0000" } if path !~ %r{/insights\z}

        asked = params[:metric].to_s.split(",")
        bad   = asked & @retired

        if bad.any?
          raise Instagram::ApiError.new(
            "(#100) The value must be a valid insights metric", code: 100
          )
        end

        { "data" => asked.map { |m| { "name" => m, "values" => [ { "value" => @values.fetch(m, 1) } ] } } }
      end
    end

    def with_client(client)
      Instagram::ApiClient.stub(:new, client) { yield }
    end

    test "returns metrics when every candidate is still served" do
      client = FakeClient.new(values: { "post_clicks" => 42 })

      result = with_client(client) { @service.fetch(@post) }

      assert_equal 42, result[:metrics]["post_clicks"]
      assert_equal "https://facebook.com/p/1", result[:permalink]
    end

    # The whole request fails when one name is retired, and Meta does not say
    # which — so the service probes and retries without it.
    test "drops a retired metric and still returns the rest" do
      client = FakeClient.new(retired: [ "post_media_view" ], values: { "post_clicks" => 7 })

      result = with_client(client) { @service.fetch(@post) }

      assert_equal 7, result[:metrics]["post_clicks"]
      assert_not result[:metrics].key?("post_media_view")
    end

    test "caches the surviving metric set so the probe runs once" do
      client = FakeClient.new(retired: [ "post_media_view" ])
      with_client(client) { @service.fetch(@post) }

      cached = AppSetting.get("facebook_insights.metrics.#{Instagram::ApiClient::GRAPH_VERSION}.photo")
      assert cached.present?, "expected the surviving metric set to be cached"
      assert_not_includes JSON.parse(cached), "post_media_view"

      second = FakeClient.new(retired: [ "post_media_view" ])
      with_client(second) { @service.fetch(@post) }

      # Page token, insights, post fields — no probe calls the second time.
      assert_equal 3, second.calls.size
    end

    test "raises when nothing is left to ask for" do
      client = FakeClient.new(retired: Facebook::InsightsService::VIDEO_METRICS)

      error = assert_raises(Instagram::ApiError) { with_client(client) { @service.fetch(@post) } }
      assert_match(/no facebook insights metrics/i, error.message)
    end

    # Meta can return reactions as one hash instead of per-reaction metrics;
    # the views read the per-reaction keys either way.
    test "spreads post_reactions_by_type_total into per-reaction keys" do
      client = FakeClient.new(
        retired: Facebook::InsightsService::REACTION_KEYS,
        values: { "post_reactions_by_type_total" => { "like" => 12, "love" => 3 } }
      )

      result = with_client(client) { @service.fetch(@post) }

      assert_equal 12, result[:metrics]["post_reactions_like_total"]
      assert_equal 3,  result[:metrics]["post_reactions_love_total"]
    end

    # When Meta serves both forms the per-type metric is canonical, whichever
    # order the two arrive in.
    test "a per-reaction metric wins over the same reaction in the hash" do
      # Only "like" is still served per type; the hash is the sole source for
      # "love", so this pins both halves of the rule at once.
      client = FakeClient.new(
        retired: Facebook::InsightsService::REACTION_KEYS - [ "post_reactions_like_total" ],
        values: {
          "post_reactions_by_type_total" => { "like" => 12, "love" => 3 },
          "post_reactions_like_total"    => 99
        }
      )

      result = with_client(client) { @service.fetch(@post) }

      assert_equal 99, result[:metrics]["post_reactions_like_total"]
      assert_equal 3,  result[:metrics]["post_reactions_love_total"]
    end

    test "a non-metric API error is not swallowed by the probe" do
      client = Object.new
      client.define_singleton_method(:get) do |_path, params = {}|
        next { "access_token" => "t" } if params[:fields] == "access_token"
        raise Instagram::ApiError.new("Unsupported get request", code: 803)
      end

      error = assert_raises(Instagram::ApiError) { with_client(client) { @service.fetch(@post) } }
      assert_equal 803, error.code
    end
  end
end
