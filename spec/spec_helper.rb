# frozen_string_literal: true

begin
  require "simplecov"
  SimpleCov.start do
    add_filter "/spec/"
    add_filter "/.bundle/"
  end
rescue LoadError
  # SimpleCov not available, skip coverage
end

# Load ActiveSupport::Notifications for testing
begin
  require "active_support"
  require "active_support/notifications"
rescue LoadError
  # ActiveSupport not available
end

require "dead_bro"
require "net/http"

# Run HTTP dispatcher jobs inline in specs so tests don't need to poll for
# background workers to finish.
DeadBro::Dispatcher.inline = true

# For doubles of DeadBro::Client. A request hands post_metric what it collected
# and a dispatcher worker builds the payload from it, so this builds it on
# another thread too: nothing the request keeps on its own thread may be needed.
module BuiltPayload
  def built(metric)
    payload = metric[:payload]
    return metric unless payload.respond_to?(:to_payload)

    metric.merge(payload: Thread.new { payload.to_payload }.value)
  end
end

RSpec.configure do |config|
  config.include BuiltPayload
  # Enable flags like --only-failures and --next-failure
  config.example_status_persistence_file_path = ".rspec_status"

  # Disable RSpec exposing methods globally on `Module` and `main`
  config.disable_monkey_patching!

  config.expect_with :rspec do |c|
    c.syntax = :expect
  end
end
