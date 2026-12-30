# frozen_string_literal: true

require "test_helper"

class Buffer::TikTokMetricsSyncTest < ActiveSupport::TestCase
  # Serves the posts one per page.
  class FakeBuffer
    attr_accessor :posts

    def query(document, variables = {})
      case document
      when Buffer::TikTokChannel::CHANNELS then { "channels" => [ { "id" => "tt", "service" => "tiktok" } ] }
      when Buffer::TikTokMetricsSync::POSTS
        index = variables[:after].to_i
        { "posts" => { "edges" => [ { "node" => posts[index] } ],
                       "pageInfo" => { "hasNextPage" => index + 1 < posts.size, "endCursor" => (index + 1).to_s } } }
      else { "account" => { "organizations" => [ { "id" => "org" } ] } }
      end
    end
  end

  def buffer_post(id, metrics)
    { "id" => id, "text" => "Caption #{id}", "sentAt" => "2025-07-28T17:04:42.695Z",
      "externalLink" => "https://www.tiktok.com/@cainandcoband/video/#{id}?utm_source=1",
      "metrics" => metrics&.map { |type, value| { "type" => type, "value" => value } } }
  end

  setup { @buffer = FakeBuffer.new }

  def sync = Buffer::TikTokMetricsSync.new(@buffer).run

  test "saves every page, updates on the next run and skips posts without numbers" do
    @buffer.posts = [ buffer_post("1", "views" => 775.0, "reach" => 713.0, "reactions" => 42.0, "averageTimeWatched" => 6.44),
                      buffer_post("2", "views" => 90.0, "reach" => 0.0, "averageTimeWatched" => 0.0),
                      buffer_post("3", nil) ]
    assert_equal 2, sync

    video = TikTokVideo.find_by!(buffer_post_id: "1")
    assert_equal [ 775, 713, 42, 6.44 ], [ video.views, video.reach, video.likes, video.average_seconds_watched ]
    assert_equal "https://www.tiktok.com/@cainandcoband/video/1", video.url
    unreported = TikTokVideo.find_by!(buffer_post_id: "2")
    assert_nil unreported.reach
    assert_nil unreported.average_seconds_watched

    @buffer.posts = [ buffer_post("1", "views" => 800.0) ]
    assert_no_difference("TikTokVideo.count") { sync }
    assert_equal 800, video.reload.views
  end

  test "copies the numbers to the planned post it was published from" do
    post = planned_posts(:tiktok_draft_post)
    post.update_columns(platform_payload: { "buffer_post_id" => "1" })
    @buffer.posts = [ buffer_post("1", "views" => 12.0, "reactions" => 3.0) ]
    sync

    assert_equal({ "views" => 12, "likes" => 3, "comments" => 0, "shares" => 0 }, post.reload.cached_insights["metrics"])
  end
end
