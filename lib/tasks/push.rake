namespace :push do
  desc "Generate a VAPID key pair to paste into credentials"
  task keys: :environment do
    keys = WebPush.generate_key

    puts <<~OUT
      Add this to `bin/rails credentials:edit`:

      vapid:
        public_key: #{keys.public_key}
        private_key: #{keys.private_key}
        subject: mailto:booking@cainandco.band

      The public key is also sent to the browser, so it is not a secret;
      the private key is. Rotating them invalidates every existing
      subscription, so clear push_subscriptions if you do.
    OUT
  end

  desc "Send a test notification to every registered device (USER_ID=1)"
  task test: :environment do
    user_id = ENV.fetch("USER_ID") { User.first&.id }
    abort "No user found. Pass USER_ID=..." if user_id.blank?

    count = PushSubscription.where(user_id: user_id).count
    abort "User #{user_id} has no registered devices." if count.zero?

    NotifyUserJob.perform_later(
      user_id,
      title: "Social Media Automator",
      body:  "Push is working.",
      url:   "/media_assets"
    )
    puts "Queued a test notification to #{count} #{"device".pluralize(count)}."
  end
end
