#!/usr/bin/env ruby
# frozen_string_literal: true

module DeadBro
  module Collectors
    # SampleStore keeps the previous sample of a time series (CPU, network)
    # from one tick of the monitor to the next, for the collectors that report
    # the change since then.
    #
    # Each process keeps its own. Several on one host can be collecting (Puma
    # workers, Sidekiq), and with a shared sample each would report the change
    # since another one's tick, which can be milliseconds ago. A forked
    # process starts from its parent's: what is measured is the host's, so the
    # change since then is right for it too.
    module SampleStore
      @samples = {}

      module_function

      def load(key)
        @samples[key]
      end

      def save(key, data)
        @samples[key] = data
      end
    end
  end
end
