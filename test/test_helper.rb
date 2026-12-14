ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
require_relative "test_helpers/session_test_helper"
require_relative "test_helpers/tiktok_credentials_helper"
require "minitest/mock"

RubyLLM.configure do |config|
  config.anthropic_api_key ||= "test-api-key"
end

# SocialMediaPostAgent reads LocalLlm.enabled? once, in its class body, to pick its model and
# caching. Test workers autoload it on first use, so if that came inside a test's
# LocalLlm.stub(:enabled?, true), every later test in the worker got the local model.
# Load it before any test can stub that.
SocialMediaPostAgent

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    # Add more helper methods to be used by all tests here...
  end
end
