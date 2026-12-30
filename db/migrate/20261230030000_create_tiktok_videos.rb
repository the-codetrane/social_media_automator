# frozen_string_literal: true

class CreateTikTokVideos < ActiveRecord::Migration[8.1]
  def change
    create_table :tiktok_videos do |t|
      t.string   :buffer_post_id, null: false, index: { unique: true }
      t.string   :url
      t.text     :caption
      t.datetime :published_at, null: false
      t.integer  :views, null: false, default: 0
      t.integer  :reach
      t.integer  :likes, null: false, default: 0
      t.integer  :comments, null: false, default: 0
      t.integer  :shares, null: false, default: 0
      t.float    :average_seconds_watched
      t.timestamps
    end
  end
end
