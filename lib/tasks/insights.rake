namespace :insights do
  desc "Cache platform insights for every published Instagram/Facebook post that has none (FORCE=true to refetch all)"
  task backfill: :environment do
    scope = PlannedPost.published
      .where(platform: CollectInsightsJob::SUPPORTED_PLATFORMS)
      .where.not(external_post_id: nil)
    scope = scope.where(cached_insights: nil) unless ENV["FORCE"] == "true"

    total = scope.count
    abort "Nothing to backfill." if total.zero?

    # Meta counts insights calls per hour, and each post costs two of them
    # (the media object, then its insights edge). Spacing the work out is
    # cheaper than being throttled halfway through and retrying for an hour.
    delay = Float(ENV.fetch("DELAY", "1.5"))
    ok = failed = 0

    puts "Backfilling #{total} #{"post".pluralize(total)} at #{delay}s apart..."

    scope.order(:published_at).each_with_index do |post, i|
      CollectInsightsJob.perform_now(post.id)
      post.reload.cached_insights.present? ? ok += 1 : failed += 1
      print "\r  #{i + 1}/#{total}  cached #{ok}  failed #{failed}"
      sleep delay unless i == total - 1
    rescue => e
      failed += 1
      warn "\n  PlannedPost##{post.id}: #{e.class} #{e.message}"
    end

    puts "\nDone. #{ok} cached, #{failed} failed."
  end
end
