# frozen_string_literal: true

module DeadBro
  class SqlTrackingMiddleware
    def initialize(app)
      @app = app
    end

    # Whether the request the thread is serving is tracked, decided when it
    # enters this middleware (see #call). Read by Subscriber; nil outside it.
    TRACKED_KEY = :dead_bro_request_tracked

    def call(env)
      # Decided once, before anything is recorded: a request that can't be
      # sent (the gem disabled, as when tracking is turned off for the app in
      # the dashboard, or backing off) starts no tracking, so no SQL, memory
      # or GC data is recorded and Subscriber builds no payload for it. Its
      # sample rate is rolled once routing has picked its action (see
      # Subscriber.decide_request), and a sampled-out request stops there.
      tracked = tracking_enabled?
      Thread.current[TRACKED_KEY] = tracked
      return @app.call(env) unless tracked

      start_tracking(env)
      @app.call(env)
    ensure
      stop_tracking
    end

    private

    def tracking_enabled?
      DeadBro.configuration.tracking_enabled?
    rescue *DeadBro::CONTAINED_ERRORS
      false
    end

    # Setup and teardown both run inside the host's request: if either raised,
    # the host would get a 500 (or, from teardown, have its own response or
    # exception replaced by ours). Tracking is best-effort, the request is not.
    def start_tracking(env)
      # Capture rack entry time before any setup so middleware overhead is accurately measured.
      rack_entry = Time.now
      Thread.current[DeadBro::TRACKING_START_TIME_KEY] = rack_entry

      # Before anything is recorded: a super sample has no limits from here on.
      DeadBro::SuperSample.start_tracking

      # Queue time: gap between when the upstream proxy accepted the connection and when a Rack
      # worker picked it up. Heroku sets X-Request-Start as "t=<microseconds>"; nginx typically
      # uses "t=<seconds.ms>". Both are parsed below.
      Thread.current[:dead_bro_queue_duration_ms] = parse_queue_start(env, rack_entry)

      # Clear logs for this request
      DeadBro.logger.clear

      # Record what the app logs through Rails.logger (off unless the app's
      # rails_logs_enabled setting is on)
      DeadBro::RailsLogs.start

      # Start SQL tracking for this request
      if defined?(DeadBro::SqlSubscriber)
        DeadBro::SqlSubscriber.start_request_tracking
      end

      # Start the span tree, measured from the same rack entry
      DeadBro::SpanTracker.start_request(rack_entry) if defined?(DeadBro::SpanTracker)

      # Start cache tracking for this request
      if defined?(DeadBro::CacheSubscriber)
        DeadBro::CacheSubscriber.start_request_tracking
      end

      # Start Redis tracking for this request
      if defined?(DeadBro::RedisSubscriber)
        DeadBro::RedisSubscriber.start_request_tracking
      end

      # Start view rendering tracking for this request
      if defined?(DeadBro::ViewRenderingSubscriber)
        DeadBro::ViewRenderingSubscriber.start_request_tracking
      end

      # Start lightweight memory tracking for this request
      if defined?(DeadBro::LightweightMemoryTracker)
        DeadBro::LightweightMemoryTracker.start_request_tracking
      end

      # Decide once whether this request pays for heavy allocation tracking
      # (flag + per-request sampling). Cache the decision so the matching stop
      # in Subscriber agrees with this start.
      alloc_active = DeadBro.configuration.allocation_tracking_active?
      Thread.current[:dead_bro_alloc_active] = alloc_active

      # Start detailed memory + allocation-source tracking when active
      if alloc_active
        DeadBro::MemoryTrackingSubscriber.start_request_tracking if defined?(DeadBro::MemoryTrackingSubscriber)
        DeadBro::AllocationSourceSampler.start if defined?(DeadBro::AllocationSourceSampler)
      end

      # Start Elasticsearch tracking for this request
      if defined?(DeadBro::ElasticsearchSubscriber)
        DeadBro::ElasticsearchSubscriber.start_request_tracking
      end

      # Start DB connection pool wait tracking
      if defined?(DeadBro::DbConnectionSubscriber)
        DeadBro::DbConnectionSubscriber.start_request_tracking
      end

      # Start GC pressure tracking — snapshot before any app code runs
      DeadBro::GcTracker.start_request_tracking if defined?(DeadBro::GcTracker)

      # Start per-phase allocation attribution (~0.1ms; under memory tracking)
      if DeadBro.configuration.memory_tracking_enabled && defined?(DeadBro::MemoryPhaseTracker)
        DeadBro::MemoryPhaseTracker.start_request_tracking
      end

      # Start AR object instantiation counting for this request
      DeadBro::ArObjectTracker.start_request_tracking if defined?(DeadBro::ArObjectTracker)

      # Start CPU time tracking for this request (thread-local clock)
      DeadBro::CpuTracker.start_request_tracking if defined?(DeadBro::CpuTracker)

      # Start user-defined watch block tracking for this request
      DeadBro::WatchTracker.start_request_tracking if defined?(DeadBro::WatchTracker)

      # Start outgoing HTTP accumulation for this request
      DeadBro::EventBuffer.start(:dead_bro_http_events)
    rescue *DeadBro::CONTAINED_ERRORS
    end

    def stop_tracking
      # Clean up thread-local storage
      DeadBro::SqlSubscriber.reset_request_tracking if defined?(DeadBro::SqlSubscriber)

      # Event buffers: an empty one is kept for the thread's next request.
      DeadBro::EventBuffer.stop(DeadBro::CacheSubscriber::THREAD_LOCAL_KEY) if defined?(DeadBro::CacheSubscriber)
      DeadBro::EventBuffer.stop(DeadBro::RedisSubscriber::THREAD_LOCAL_KEY) if defined?(DeadBro::RedisSubscriber)
      DeadBro::EventBuffer.stop(:dead_bro_elasticsearch_events)
      DeadBro::EventBuffer.stop(:dead_bro_http_events)

      if defined?(DeadBro::ViewRenderingSubscriber)
        Thread.current[:dead_bro_view_events]
        Thread.current[:dead_bro_view_events] = nil
      end

      # Kept for the thread's next request, emptied of any frame left behind.
      Thread.current[DeadBro::LightweightMemoryTracker::THREAD_LOCAL_KEY]&.clear if defined?(DeadBro::LightweightMemoryTracker)

      # Clean up DB connection tracking and tracking start time.
      # The calls below rescue on their own: teardown has to finish, so one
      # failing step must not skip the ones after it.
      Thread.current[:dead_bro_queue_duration_ms] = nil
      begin
        DeadBro::DbConnectionSubscriber.reset if defined?(DeadBro::DbConnectionSubscriber)
      rescue *DeadBro::CONTAINED_ERRORS
      end
      Thread.current[DeadBro::GcTracker::THREAD_KEY] = nil if defined?(DeadBro::GcTracker)
      # Bypass stop_request_tracking intentionally — cleanup only, no return value needed here.
      Thread.current[DeadBro::ArObjectTracker::THREAD_KEY] = nil if defined?(DeadBro::ArObjectTracker)
      Thread.current[DeadBro::CpuTracker::THREAD_KEY] = nil if defined?(DeadBro::CpuTracker)
      Thread.current[DeadBro::MemoryPhaseTracker::THREAD_KEY] = nil if defined?(DeadBro::MemoryPhaseTracker)
      # Safety net: ensure allocation tracing is never left running across
      # requests (Subscriber normally stops it after analyzing).
      if Thread.current[:dead_bro_alloc_active]
        begin
          DeadBro::AllocationSourceSampler.stop if defined?(DeadBro::AllocationSourceSampler)
        rescue *DeadBro::CONTAINED_ERRORS
        end
      end
    rescue *DeadBro::CONTAINED_ERRORS
      # Backstop for anything unforeseen above.
    ensure
      # Left on until here: the line Rails logs when the action has completed
      # comes after Subscriber has built the request's payload.
      DeadBro::RailsLogs.stop
      Thread.current[:dead_bro_alloc_active] = nil
      Thread.current[TRACKED_KEY] = nil
      # Also for a request whose action never finished (see Subscriber.decide_request).
      Thread.current[DeadBro::Subscriber::DECISION_KEY] = nil if defined?(DeadBro::Subscriber)
      Thread.current[DeadBro::TRACKING_START_TIME_KEY] = nil
      # Also for a drawn request that never reached a controller action.
      DeadBro::SuperSample.finish_request
      # Keeps the spans (and a payload held for the middleware chain) until
      # the outermost middleware returns.
      DeadBro::SpanTracker.stop_request if defined?(DeadBro::SpanTracker)
    end

    def parse_queue_start(env, rack_entry)
      raw = env["HTTP_X_REQUEST_START"] || env["HTTP_X_QUEUE_START"]
      return nil if raw.nil? || raw.empty?

      # Strip "t=" prefix used by Heroku and nginx
      raw = raw.sub(/\At=/, "")
      num = raw.to_f
      return nil if num <= 0

      request_start =
        if num > 1_000_000_000_000_000 # microseconds (Heroku)
          Time.at(num / 1_000_000.0)
        elsif num > 1_000_000_000_000 # milliseconds
          Time.at(num / 1_000.0)
        else # seconds (nginx)
          Time.at(num)
        end

      # Guard against clocks being out of sync or wildly misconfigured proxy timestamps.
      # Cap at 60 s — anything larger almost certainly means the header value is wrong.
      diff_ms = ((rack_entry - request_start) * 1000.0).round(2)
      diff_ms >= 0 && diff_ms <= 60_000 ? diff_ms : nil
    rescue
      nil
    end
  end
end
