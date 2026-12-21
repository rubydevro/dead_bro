# frozen_string_literal: true

require "digest"
require "uri"
require "active_support/notifications"

module DeadBro
  class Subscriber
    EVENT_NAME = "process_action.action_controller"
    # The notification fields build_payload reads (see capture_request).
    PAYLOAD_KEYS = %i[controller action format method path status params view_runtime db_runtime cache_hits cache_misses exception exception_object].freeze

    def self.subscribe!(client: Client.new)
      # A request drawn as a super sample stays one when its type needs one.
      ActiveSupport::Notifications.subscribe("start_processing.action_controller", DeadBro::SuperSample::RequestListener.new)
      # Then whether the request is sent at all (see decide_request). After the
      # super sample listener, which it reads, and before SpanTracker's, so a
      # request that isn't sent opens no action span.
      ActiveSupport::Notifications.subscribe("start_processing.action_controller", StartListener.new)

      ActiveSupport::Notifications.subscribe(EVENT_NAME) do |name, started, finished, _unique_id, data|
        # It stays one until this block is left (see ensure), so what is built
        # for its payload here isn't cut either.
        super_sample = DeadBro::SuperSample.request?

        # An exception the action raised is this listener's to report (or to
        # drop with an excluded request) — ErrorMiddleware must not send it again.
        mark_reported(data)

        # Closes the action span opened at start_processing, whether or not
        # this request is sent.
        DeadBro::SpanTracker.finish_action(started, finished)

        # SqlTrackingMiddleware started no tracking for this request: the gem
        # was disabled or backing off when it came in. Nothing to build or release,
        # but either way a heartbeat, at most once a minute, lets the gem notice
        # when tracking is turned back on or the limit is lifted.
        if Thread.current[DeadBro::SqlTrackingMiddleware::TRACKED_KEY] == false
          client.post_heartbeat if DeadBro.configuration.heartbeat_due?
          next
        end

        has_error = data[:exception] || data[:exception_object]

        # What decide_request made of this request when its action started:
        # :sampled, :sampled_out or :excluded, or nil when it made nothing (no
        # SqlTrackingMiddleware in front of the action), in which case it is
        # decided below.
        decision = Thread.current[DECISION_KEY]
        # Its tracking was stopped then: an excluded request sends nothing, a
        # sampled-out one only its error.
        next if decision == :excluded
        if decision == :sampled_out
          next unless has_error && DeadBro.configuration.tracking_enabled?

          request_type_key = "#{data[:controller]}##{data[:action]}"
          DeadBro::SpanTracker.post(client, error_event_name(data), capture_untracked_request(started, finished, data), request_type_key)
          next
        end
        decided = decision == :sampled

        # When disabled remotely, fire a heartbeat at most once per minute so the gem
        # can detect when tracking has been re-enabled, then skip all tracking.
        unless DeadBro.configuration.enabled
          client.post_heartbeat if DeadBro.configuration.heartbeat_due?
          drain_request_tracking
          next
        end

        if DeadBro.configuration.skip_tracking?
          client.post_heartbeat if DeadBro.configuration.heartbeat_due?
          drain_request_tracking
          next
        end

        # Skip excluded controllers or controller#action pairs
        # Also check exclusive_controller_actions - if defined, only track those
        notification = data.is_a?(Hash) ? data : {}
        controller_name = notification[:controller].to_s
        action_name = notification[:action].to_s
        begin
          if !decided && DeadBro.configuration.excluded_controller?(controller_name, action_name)
            drain_request_tracking
            next
          end
          unless decided || DeadBro.configuration.exclusive_controller?(controller_name, action_name)
            drain_request_tracking
            next
          end
        rescue
          drain_request_tracking
          next
        end

        request_type_key = "#{controller_name}##{action_name}"
        # Errors always ship regardless of sampling (this is what the docs promise),
        # and so does a super sample.
        unless decided || has_error || super_sample || DeadBro.configuration.should_sample?(request_type_key)
          drain_request_tracking
          next
        end

        # Only reading is done here, on the host's request thread: everything
        # the request collected is handed over as references, and the payload
        # is built, sanitized and JSON-encoded on a dispatcher worker (see
        # RequestCapture#to_payload).
        capture = capture_request(started, finished, data)
        capture.super_sample = super_sample
        event_name = has_error ? error_event_name(data) : name
        # force: true — the sampling decision (global or per-request-type) was
        # already made above; client#post_metric must not re-roll it with the
        # global-only rate, which would silently override a per-type sample rate.
        # Held until the middleware chain returns when the request runs inside
        # one (see SpanTracker.post).
        DeadBro::SpanTracker.post(client, event_name, capture, request_type_key)
      rescue *DeadBro::CONTAINED_ERRORS
        # Anything raised here would fail the host's request (see
        # DeadBro::CONTAINED_ERRORS) — drop this request's metrics instead.
        drain_request_tracking
      ensure
        Thread.current[DECISION_KEY] = nil
        DeadBro::SuperSample.finish_request
      end
    end

    # The decision decide_request made for the request the thread is serving.
    DECISION_KEY = :dead_bro_request_decision

    # start_processing.action_controller is the first point of a request where
    # its controller and action are known: whether it is sent is decided there.
    class StartListener
      def start(_name, _id, payload)
        Subscriber.decide_request(payload)
      end

      def finish(_name, _id, _payload)
      end
    end

    # Decides, before the action runs, whether the request is sent: excluded
    # (excluded_controllers / exclusive_controllers), sampled (its sample rate,
    # or a super sample) or sampled out. A request that isn't sent stops all of
    # its tracking here, so no SQL, EXPLAIN, view, cache, memory, GC or span
    # data is recorded for the rest of it. A sampled-out request that raises
    # still sends its error, without that data (see capture_untracked_request).
    #
    # Only for a request SqlTrackingMiddleware started tracking: anywhere else
    # (the exceptions app Rails dispatches to once the middleware has
    # returned, or no middleware at all) it is decided when the action
    # finishes, as it always was.
    def self.decide_request(payload)
      return unless Thread.current[DeadBro::SqlTrackingMiddleware::TRACKED_KEY]

      config = DeadBro.configuration
      controller_name = payload[:controller].to_s
      action_name = payload[:action].to_s
      decision = if config.excluded_controller?(controller_name, action_name) || !config.exclusive_controller?(controller_name, action_name)
        :excluded
      elsif DeadBro::SuperSample.request? || config.should_sample?("#{controller_name}##{action_name}")
        :sampled
      else
        :sampled_out
      end
      Thread.current[DECISION_KEY] = decision
      return if decision == :sampled

      drain_request_tracking
      DeadBro::SpanTracker.stop_request
      DeadBro::RailsLogs.stop
    rescue *DeadBro::CONTAINED_ERRORS
      # Decided when the action finishes instead.
      Thread.current[DECISION_KEY] = nil
    end

    # The capture of a sampled-out request that raised: its tracking stopped
    # when it was sampled out, so it has the request and the error but no SQL,
    # spans, views, cache, memory or GC data.
    def self.capture_untracked_request(started, finished, data)
      capture = RequestCapture.new
      capture.data = data.slice(*PAYLOAD_KEYS)
      capture.started = started
      capture.duration_ms = ((finished - started) * 1000.0).round(2)
      rack_start = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
      capture.rack_duration_ms = rack_start ? [(started - rack_start) * 1000.0, 0].max.round(2) : nil
      capture.queue_duration_ms = Thread.current[:dead_bro_queue_duration_ms]
      capture.sql_aggregates = DeadBro::SqlSubscriber::NO_AGGREGATES
      capture.transaction_events = DeadBro::SqlSubscriber::NO_TXN_EVENTS
      capture.cache_events = DeadBro::EventBuffer::NONE
      capture.redis_events = DeadBro::EventBuffer::NONE
      capture.elasticsearch_events = DeadBro::EventBuffer::NONE
      capture.http_events = DeadBro::EventBuffer::NONE
      capture.watch_events = []
      capture.allocation_phases = {}
      capture.memory_usage = memory_usage_mb
      capture.gc_end = DeadBro::GcTracker.snapshot
      capture.heap_live_slots = live_slots
      capture.user_agent = safe_user_agent(data)
      capture.request_host = raw_request_host(data)
      capture.request_id = safe_request_id(data)
      capture.user_id = extract_user_id(data)
      capture.logs = DeadBro.logger.logs
      capture_path(capture, data[:request])
      capture
    end

    # What a sampled request leaves for the dispatcher: what the trackers
    # collected and the values only the request thread can read. The payload is
    # built from it on a dispatcher worker (build_payload).
    RequestCapture = Struct.new(
      :data, :started, :duration_ms, :rack_duration_ms, :queue_duration_ms,
      :sql_aggregates, :transaction_events, :cache_events, :redis_events, :elasticsearch_events,
      :db_connection_wait_ms, :db_connection_checkouts, :gc_start, :gc_end, :heap_live_slots,
      :ar_instantiation_count, :cpu_time_ms, :view_aggregates, :watch_events, :allocation_phases,
      :memory_usage, :memory_events, :memory_performance, :memory_frame, :memory_end_time,
      :http_events, :user_agent, :request_host, :request_id, :user_id, :logs,
      :filtered_path, :spans, :spans_dropped, :super_sample
    ) do
      # Called by the dispatcher worker (Client#post_metric). The limits of a
      # super sample go by the thread, so the worker takes them on for it.
      def to_payload
        DeadBro::SuperSample.building(super_sample) { Subscriber.build_payload(self) }
      end

      # Called on the request thread when a payload held for the middleware
      # chain is sent (SpanTracker.flush): the lines logged since the capture,
      # such as Rails' "Completed 200 OK", are sent too. Recording has stopped
      # by then, so the worker gets a list nothing adds to.
      def refresh_logs
        self.logs = DeadBro.logger.logs
      end
    end

    # Runs on the request thread: stops every tracker and keeps what it
    # collected, unsorted and unformatted.
    def self.capture_request(started, finished, data)
      capture = RequestCapture.new
      # Only the fields build_payload reads: the notification payload itself
      # holds the Rack env and the response, which a backed-up dispatcher queue
      # would keep alive.
      capture.data = data.slice(*PAYLOAD_KEYS)
      capture.started = started
      capture.duration_ms = ((finished - started) * 1000.0).round(2)

      # Time spent in Rack middleware before ActionController took over (routing, session, auth, etc.)
      rack_start = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
      capture.rack_duration_ms = rack_start ? ([((started - rack_start) * 1000.0), 0].max).round(2) : nil
      capture.queue_duration_ms = Thread.current[:dead_bro_queue_duration_ms]

      # Stop SQL tracking and get collected queries (this was started by the request)
      capture.sql_aggregates = DeadBro::SqlSubscriber.stop_request_tracking(sorted: false)
      capture.transaction_events = DeadBro::SqlSubscriber.last_transaction_events

      # Stop cache, redis, and elasticsearch tracking
      capture.cache_events = defined?(DeadBro::CacheSubscriber) ? DeadBro::CacheSubscriber.stop_request_tracking : []
      capture.redis_events = defined?(DeadBro::RedisSubscriber) ? DeadBro::RedisSubscriber.stop_request_tracking : []
      capture.elasticsearch_events = defined?(DeadBro::ElasticsearchSubscriber) ? DeadBro::ElasticsearchSubscriber.stop_request_tracking : []

      # Stop DB connection pool wait tracking
      if defined?(DeadBro::DbConnectionSubscriber)
        capture.db_connection_wait_ms = DeadBro::DbConnectionSubscriber.wait_ms
        capture.db_connection_checkouts = DeadBro::DbConnectionSubscriber.checkouts
        DeadBro::DbConnectionSubscriber.reset
      end

      # GC pressure — one snapshot closes the request; the worker diffs it
      capture.gc_start = DeadBro::GcTracker.take_start
      capture.gc_end = DeadBro::GcTracker.snapshot
      capture.heap_live_slots = live_slots

      # Stop AR object instantiation tracking
      capture.ar_instantiation_count = defined?(DeadBro::ArObjectTracker) ? DeadBro::ArObjectTracker.stop_request_tracking : nil

      # Stop CPU time tracking — thread CPU time consumed by this request
      capture.cpu_time_ms = defined?(DeadBro::CpuTracker) ? DeadBro::CpuTracker.stop_request_tracking : nil

      # Stop view rendering tracking and get collected view events
      capture.view_aggregates = DeadBro::ViewRenderingSubscriber.take_aggregates

      capture.watch_events = defined?(DeadBro::WatchTracker) ? DeadBro::WatchTracker.stop_request_tracking : []

      # Per-phase allocation attribution (under memory tracking) — which phase
      # allocated the request's objects (sql / view / elasticsearch).
      capture.allocation_phases = if DeadBro.configuration.memory_tracking_enabled && defined?(DeadBro::MemoryPhaseTracker)
        DeadBro::MemoryPhaseTracker.stop_request_tracking
      else
        {}
      end

      capture.memory_usage = memory_usage_mb
      # Stop memory tracking and get collected memory data. The decision to do
      # heavy allocation tracking was made (and sampled) at request start.
      if Thread.current[:dead_bro_alloc_active] && defined?(DeadBro::MemoryTrackingSubscriber)
        detailed_memory = DeadBro::MemoryTrackingSubscriber.stop_request_tracking
        memory_performance = DeadBro::MemoryTrackingSubscriber.analyze_memory_performance(detailed_memory)

        # Allocation-source + by-bytes-type diagnostics. Read the trace data
        # before stopping the sampler (stop clears the source locations).
        if defined?(DeadBro::AllocationSourceSampler)
          growth = (detailed_memory[:memory_after].to_f - detailed_memory[:memory_before].to_f)
          source_analysis = DeadBro::AllocationSourceSampler.analyze(memory_growth_mb: growth)
          DeadBro::AllocationSourceSampler.stop
          if source_analysis.is_a?(Hash) && source_analysis.any?
            memory_performance[:allocation_sources] = source_analysis[:by_source]
            memory_performance[:memsize_by_type] = source_analysis[:by_type_bytes]
            memory_performance[:allocation_sample_rate] = source_analysis[:sample_rate]
            memory_performance[:allocation_sources_skipped] = source_analysis[:skipped] if source_analysis[:skipped]
          end
        end

        # Keep memory_events compact and user-friendly (no large raw arrays)
        capture.memory_events = {
          memory_before: detailed_memory[:memory_before],
          memory_after: detailed_memory[:memory_after],
          duration_seconds: detailed_memory[:duration_seconds],
          allocations_count: (detailed_memory[:allocations] || []).length,
          memory_snapshots_count: (detailed_memory[:memory_snapshots] || []).length,
          large_objects_count: (detailed_memory[:large_objects] || []).length
        }
        capture.memory_performance = memory_performance
      else
        # The worker works the lightweight metrics out from these readings.
        capture.memory_frame = DeadBro::LightweightMemoryTracker.take_frame
        capture.memory_end_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      capture.http_events = DeadBro::EventBuffer.stop(:dead_bro_http_events)
      capture.user_agent = safe_user_agent(data)
      capture.request_host = raw_request_host(data)
      capture.request_id = safe_request_id(data)
      capture.user_id = extract_user_id(data)
      capture.logs = DeadBro.logger.logs
      capture_path(capture, data[:request])
      # The span tree (see SpanTracker); the middleware spans are added when
      # the payload is sent.
      capture.spans = DeadBro::SpanTracker.payload_spans
      capture.spans_dropped = DeadBro::SpanTracker.payload_spans_dropped if capture.spans
      capture
    end

    # The worker doesn't get the request, so what safe_path reads from it is
    # read here: the path the request's own filter already went over or, on
    # Rails 6.0, the raw one, which the worker filters.
    def self.capture_path(capture, request)
      if request.respond_to?(:filtered_path)
        capture.filtered_path = request.filtered_path.to_s
      elsif capture.data[:path].nil? && request.respond_to?(:path)
        capture.data[:path] = request.path
      end
    rescue
      capture.filtered_path = "" # Never the query string unfiltered.
    end
    private_class_method :capture_path

    # The payload's path, from a capture (see capture_path).
    def self.captured_path(capture)
      return safe_path(capture.data) unless capture.filtered_path

      filter_url(capture.filtered_path)
    rescue
      ""
    end
    private_class_method :captured_path

    # Runs on the dispatcher worker: the payload the listener used to build on
    # the request thread, from a RequestCapture.
    def self.build_payload(capture)
      data = capture.data
      duration_ms = capture.duration_ms
      rack_duration_ms = capture.rack_duration_ms
      sql_queries = DeadBro::SqlSubscriber.sort_aggregates(capture.sql_aggregates)
      transaction_events = capture.transaction_events
      cache_events = capture.cache_events
      redis_events = capture.redis_events
      elasticsearch_events = capture.elasticsearch_events
      db_connection_stats = {wait_ms: capture.db_connection_wait_ms&.round(2), checkouts: capture.db_connection_checkouts}
      gc_end = capture.gc_end || {}
      gc_pressure = capture.gc_start ? DeadBro::GcTracker.diff(capture.gc_start, gc_end) : {}
      gc_stats = gc_stats_from(gc_end, capture.heap_live_slots)
      ar_instantiation_count = capture.ar_instantiation_count
      cpu_time_ms = capture.cpu_time_ms
      view_events = DeadBro::ViewRenderingSubscriber.sort_aggregates(capture.view_aggregates)
      view_performance = DeadBro::ViewRenderingSubscriber.analyze_view_performance(view_events)
      watch_events = capture.watch_events
      allocation_phases = capture.allocation_phases

      if capture.memory_events
        memory_events = capture.memory_events
        memory_performance = capture.memory_performance
      else
        lightweight_memory = DeadBro::LightweightMemoryTracker.result(capture.memory_frame,
          memory_after: capture.memory_usage, gc_count_after: gc_stats[:count] || 0,
          heap_pages_after: gc_stats[:heap_allocated_pages] || 0, finished_at: capture.memory_end_time)
        # Separate raw readings from derived performance metrics to avoid duplicating data
        memory_events = {
          memory_before: lightweight_memory[:memory_before],
          memory_after: lightweight_memory[:memory_after]
        }
        memory_performance = {
          memory_growth_mb: lightweight_memory[:memory_growth_mb],
          gc_count_increase: lightweight_memory[:gc_count_increase],
          heap_pages_increase: lightweight_memory[:heap_pages_increase],
          duration_seconds: lightweight_memory[:duration_seconds]
        }
      end

      # Record memory sample for leak detection (only if memory tracking enabled),
      # at most once a minute per process.
      if DeadBro.configuration.memory_tracking_enabled && DeadBro::MemoryLeakDetector.sample_due?
        DeadBro::MemoryLeakDetector.record_memory_sample({
          memory_usage: capture.memory_usage,
          gc_count: gc_stats[:count],
          heap_pages: gc_stats[:heap_allocated_pages],
          object_count: gc_stats[:heap_live_slots],
          request_id: capture.request_id,
          controller: data[:controller],
          action: data[:action]
        })
      end

      # Everything captured during the request regardless of outcome — shared between
      # the error and success payloads below so an errored request (e.g. a lock wait
      # timeout raised mid-transaction) still ships the SQL/cache/memory/etc data that
      # led up to it, not just the exception. This used to be built only for the
      # success path, so every errored request shipped with sql_count: 0 and no trace
      # even though the gem had already captured it.
      detail_fields = {
        view_runtime_ms: data[:view_runtime],
        db_runtime_ms: data[:db_runtime],
        memory_usage: capture.memory_usage,
        gc_stats: gc_stats,
        sql_count: sql_count(sql_queries),
        sql_cached_count: sql_cached_count(sql_queries),
        sql_queries: sql_queries,
        transaction_events: transaction_events,
        http_outgoing: capture.http_events || [],
        cache_events: cache_events,
        redis_events: redis_events,
        elasticsearch_events: elasticsearch_events,
        cache_hits: cache_hits(data),
        cache_misses: cache_misses(data),
        view_events: view_events,
        view_performance: view_performance,
        memory_events: memory_events,
        memory_performance: memory_performance,
        allocation_phases: allocation_phases,
        rack_duration_ms: rack_duration_ms,
        queue_duration_ms: capture.queue_duration_ms,
        db_connection_wait_ms: db_connection_stats[:wait_ms],
        db_connection_checkouts: db_connection_stats[:checkouts],
        gc_pressure: gc_pressure,
        ar_instantiation_count: ar_instantiation_count,
        cpu_time_ms: cpu_time_ms,
        watch_events: watch_events,
        logs: capture.logs
      }
      detail_fields[:super_sample] = true if capture.super_sample
      if capture.spans
        detail_fields[:spans] = capture.spans
        detail_fields[:spans_dropped] = capture.spans_dropped if capture.spans_dropped
      end

      # Report exceptions attached to this action (e.g. controller/view errors)
      if data[:exception] || data[:exception_object]
        exception_class, exception_message = data[:exception] if data[:exception]
        exception_obj = data[:exception_object]
        backtrace = Array(exception_obj&.backtrace).first(DeadBro::SuperSample.limit(50))
        backtrace = backtrace.map { |line| sanitize_string(line) }
        message = DeadBro::SuperSample.cut((exception_message || exception_obj&.message).to_s, 1000)

        error_payload = detail_fields.merge(
          controller: data[:controller],
          action: data[:action],
          format: data[:format],
          method: data[:method],
          path: captured_path(capture),
          status: data[:status],
          duration_ms: duration_ms,
          rails_env: DeadBro.env,
          host: DeadBro.safe_hostname,
          request_host: normalize_request_host(capture.request_host),
          request_id: capture.request_id,
          process_kind: DeadBro.process_kind,
          params: safe_params(data),
          user_agent: capture.user_agent,
          user_id: capture.user_id,
          exception_class: exception_class || exception_obj&.class&.name,
          message: sanitize_string(message),
          backtrace: backtrace,
          fingerprint: compute_error_fingerprint(exception_obj),
          cause_chain: build_cause_chain(exception_obj),
          error: true
        )
        return error_payload
      end

      payload = detail_fields.merge(
        controller: data[:controller],
        action: data[:action],
        format: data[:format],
        method: data[:method],
        path: captured_path(capture),
        status: data[:status],
        # getutc, not utc: Time#utc converts in place, and other listeners of
        # this event got the same Time object.
        started_at: capture.started.getutc.iso8601(3),
        duration_ms: duration_ms,
        host: DeadBro.safe_hostname,
        request_host: normalize_request_host(capture.request_host),
        request_id: capture.request_id,
        rails_env: DeadBro.env,
        process_kind: DeadBro.process_kind,
        params: safe_params(data),
        user_agent: capture.user_agent,
        user_id: capture.user_id
      )
      payload
    end

    def self.error_event_name(data)
      exception_class, = data[:exception] if data[:exception]
      (exception_class || data[:exception_object]&.class&.name || "exception").to_s
    end

    # Release per-subscriber thread-local state when we've decided not to build
    # a payload (disabled / excluded / sampled out). Without this, a subsequent
    # request reusing the same Puma thread would see stale queries/events.
    def self.drain_request_tracking
      # wait_for_explains: false — the result is discarded, so don't block this
      # thread waiting on pending EXPLAIN plans.
      # stop_request_tracking also pops the transaction-events stack (see its comment).
      DeadBro::SqlSubscriber.stop_request_tracking(wait_for_explains: false, sorted: false) if defined?(DeadBro::SqlSubscriber)
      DeadBro::CacheSubscriber.stop_request_tracking if defined?(DeadBro::CacheSubscriber)
      DeadBro::RedisSubscriber.stop_request_tracking if defined?(DeadBro::RedisSubscriber)
      DeadBro::ElasticsearchSubscriber.stop_request_tracking if defined?(DeadBro::ElasticsearchSubscriber)
      DeadBro::ViewRenderingSubscriber.take_aggregates if defined?(DeadBro::ViewRenderingSubscriber)
      DeadBro::LightweightMemoryTracker.take_frame if defined?(DeadBro::LightweightMemoryTracker)
      DeadBro::MemoryPhaseTracker.stop_request_tracking if defined?(DeadBro::MemoryPhaseTracker)
      if Thread.current[:dead_bro_alloc_active]
        DeadBro::MemoryTrackingSubscriber.stop_request_tracking if defined?(DeadBro::MemoryTrackingSubscriber)
        DeadBro::AllocationSourceSampler.stop if defined?(DeadBro::AllocationSourceSampler)
      end
      Thread.current[:dead_bro_alloc_active] = nil
      DeadBro::EventBuffer.stop(:dead_bro_http_events)
      DeadBro::DbConnectionSubscriber.reset if defined?(DeadBro::DbConnectionSubscriber)
      DeadBro::GcTracker.take_start if defined?(DeadBro::GcTracker)
      DeadBro::ArObjectTracker.stop_request_tracking if defined?(DeadBro::ArObjectTracker)
      DeadBro::CpuTracker.stop_request_tracking if defined?(DeadBro::CpuTracker)
      DeadBro::WatchTracker.stop_request_tracking if defined?(DeadBro::WatchTracker)
    rescue
      # Best effort — draining must never raise from the notifications callback.
    end

    # Set in the Rack env when the controller action raised. The exception then
    # passes ErrorMiddleware on its way out (in production DebugExceptions
    # re-raises it), which skips flagged requests so one error is one POST.
    REPORTED_ENV_KEY = "dead_bro.reported"

    def self.mark_reported(data)
      return unless data[:exception] || data[:exception_object]

      # The payload carries the request since Rails 6.1. Not data[:headers]:
      # ActionDispatch::Http::Headers#env is a copy, the flag would be lost.
      request = data[:request]
      env = request.env if request.respond_to?(:env)
      env[REPORTED_ENV_KEY] = true if env.is_a?(Hash)
    rescue
      # Best effort — without the flag ErrorMiddleware reports the exception too.
    end

    # The request's path, with the query string filtered the way its params
    # are: the app's filter_parameters, then DeadBro's own list on top.
    def self.safe_path(data)
      request = data[:request]
      # Filtered with the app's filter_parameters. Rails 7.1+ puts the same in
      # the payload; 6.1 and 7.0 put the raw request.fullpath there.
      return filter_url(request.filtered_path) if request.respond_to?(:filtered_path)

      # Rails 6.0 doesn't pass the request: its raw fullpath gets the app's
      # list here.
      filter_url(data[:path] || request&.path, DeadBro.parameter_filter)
    rescue
      "" # Never the query string unfiltered.
    end

    def self.safe_params(data)
      return {} unless data[:params]

      params = data[:params]
      begin
        params = params.to_unsafe_h if params.respond_to?(:to_unsafe_h)
      rescue
      end

      unless params.is_a?(Hash)
        return {}
      end

      # Remove router-provided keys that we already send at top-level
      router_keys = %w[controller action format]

      filtered = params.dup
      router_keys.each { |k| filtered.delete(k) || filtered.delete(k.to_sym) }

      # Truncate deeply to keep payload small and safe. truncate_value also redacts
      # sensitive keys at every nesting level (e.g. user[password]). A super
      # sample's params are redacted the same way, with a hundred times the room.
      truncate_value(
        filtered,
        max_str: DeadBro::SuperSample.limit(200),
        max_array: DeadBro::SuperSample.limit(20),
        max_hash_keys: DeadBro::SuperSample.limit(30)
      )
    rescue
      {}
    end

    def self.sanitize_string(str)
      DeadBro::Sanitizer.string(str)
    end

    # Matched against a key segment (delimited by start/end, underscore, dash, or
    # bracket) so nested and prefixed/suffixed keys are caught — e.g. user[password],
    # access_token, client_secret — without redacting innocent keys like
    # passenger_count or cardinality.
    SENSITIVE_WORDS = "password|passwd|secret|token|api_?key|access_?key|auth|authorization|credential|ssn|credit_?card|card_?number|cvv|cvc"
    SENSITIVE_SEGMENT_RE = /(?:\A|[_\-\[])(#{SENSITIVE_WORDS})(?:\z|[_\-\]])/i
    # The same words anywhere in a string: one cheap match tells that a query
    # string names nothing sensitive.
    SENSITIVE_WORD_RE = /#{SENSITIVE_WORDS}/i

    def self.sensitive_key?(key)
      SENSITIVE_SEGMENT_RE.match?(key.to_s)
    end

    # A copy of value in which every value stored under a sensitive key is
    # "[FILTERED]", at any depth: a key pattern matches (by default the keys
    # sensitive_key? matches) or, given filter (see DeadBro.parameter_filter),
    # a key the app's filter_parameters name. With a filter, pass value through
    # Sanitizer.deep first: its patterns raise on a key that isn't valid UTF-8.
    def self.redact_sensitive(value, filter = nil, pattern: SENSITIVE_SEGMENT_RE)
      case value
      when Hash
        # The filter takes the whole hash, levels below included, so that a
        # nested filter ("user.email") sees the full key.
        value = filter.filter(value) if filter
        value.each_with_object({}) do |(k, v), memo|
          # Scrubbed first: the pattern raises on a key that isn't valid UTF-8.
          k = sanitize_string(k) if k.is_a?(String)
          memo[k] = pattern.match?(k.to_s) ? "[FILTERED]" : redact_sensitive(v, pattern: pattern)
        end
      when Array
        value.map { |v| redact_sensitive(v, filter, pattern: pattern) }
      else
        value
      end
    end

    # url (a path or a full URL) with its query string filtered: each
    # name=value pair whose name is sensitive gets "[FILTERED]" as its value,
    # the rest is kept as it was sent. Sensitive are the names sensitive_key?
    # matches and, given filter (see DeadBro.parameter_filter), the ones the
    # app's filter_parameters name, which is what Rails' request.filtered_path
    # does. E-mail addresses and phone numbers are filtered whatever the
    # app's list says: by their name (Secrets.personal_name?), and an e-mail
    # address by its look too.
    def self.filter_url(url, filter = nil)
      url = sanitize_string(url)
      return url unless url.include?("?")

      base, query = url.split("?", 2)
      # This runs on every request with a query string, and most have none of
      # the words in them. Names are matched as sent here: a word spelled with
      # %-encoded letters, which browsers don't send, isn't caught.
      return url if filter.nil? && !SENSITIVE_WORD_RE.match?(query) && !DeadBro::Secrets.may_be_personal?(query)

      pairs = query.split(/([&;])/).map do |part|
        name, value = part.split("=", 2)
        next part if value.nil?

        key = query_param_name(name)
        if sensitive_key?(key) || personal_param?(key, value)
          "#{name}=[FILTERED]"
        elsif filter
          "#{name}=#{filter.filter(key => value)[key]}"
        else
          part
        end
      end
      "#{base}?#{pairs.join}"
    end

    # Whether a query param holds an e-mail address or a phone number.
    def self.personal_param?(key, value)
      DeadBro::Secrets.personal_name?(key) || DeadBro::Secrets.email?(percent_decoded(value))
    end
    private_class_method :personal_param?

    # The param name as Rails sees it: user%5Bemail%5D is user[email].
    def self.query_param_name(name)
      return name unless name.include?("%") || name.include?("+")

      sanitize_string(URI.decode_www_form_component(name))
    rescue ArgumentError
      name # Not valid %-encoding: matched as sent.
    end
    private_class_method :query_param_name

    # The credentials of a URL (scheme://user:password@host), up to the last
    # "@" before its path: a password may hold one unencoded.
    URL_CREDENTIALS_RE = %r{\A((?:[a-z][a-z0-9+.-]*:)?//)[^/?#]*@}i
    # What Google's APIs, among others, take the API key as. Only as the whole
    # name (a sort_key isn't one), and not one of Secrets' names: a "key"
    # column of the app's own is rarely a secret.
    OUTGOING_KEY_RE = /\Akey\z/i

    # url (a path or a full URL) of a request the app sends to another
    # service, as it is recorded: without its credentials and its fragment,
    # and with "[FILTERED]" for the query values that are secrets. The other
    # values (ids, search terms, page numbers) tell one call from another and
    # are kept.
    #
    # A value is a secret when its name says so (Secrets.name?, "key", the
    # app's filter_parameters), or when it looks like one (Secrets.value?):
    # another service calls its key what it likes (appid, k, ...), so the
    # names alone wouldn't catch them all.
    def self.outgoing_url(url)
      url = sanitize_string(url)
      url = url[0, url.index("#")] if url.include?("#")
      url = url.sub(URL_CREDENTIALS_RE, '\1') if url.include?("@")

      base, query = url.split("?", 2)
      return url unless query&.include?("=")

      filter = DeadBro.parameter_filter
      "#{base}?#{query.split("&", -1).map { |pair| outgoing_pair(pair, filter) }.join("&")}"
    end

    def self.outgoing_pair(pair, filter)
      name, value = pair.split("=", 2)
      return pair if value.nil? || value.empty?

      # a=1;email=...: a server may split pairs at ";" too. What follows the
      # first value is read as a pair of its own, and a secret in it takes
      # everything up to the next "&" with it. So when a pair follows, the
      # look of the first value alone tells whether it is a secret: the pair
      # is told on its own.
      first, rest = value.split(";", 2)
      key = query_param_name(name)
      return "#{name}=[FILTERED]" if outgoing_secret?(key, rest&.include?("=") ? first : value)

      if filter
        filtered = filter.filter(key => value)[key]
        return "#{name}=#{filtered}" unless filtered == value
      end

      rest.nil? ? pair : "#{name}=#{first};#{outgoing_pair(rest, filter)}"
    end
    private_class_method :outgoing_pair

    def self.outgoing_secret?(key, value)
      DeadBro::Secrets.name?(key) || OUTGOING_KEY_RE.match?(key) || DeadBro::Secrets.value?(percent_decoded(value))
    end
    private_class_method :outgoing_secret?

    # value with its %XX escapes read. "+" stays: unescaped, it is part of a
    # Base64 key more often than it is a space.
    def self.percent_decoded(value)
      return value unless value.include?("%")

      sanitize_string(value.b.gsub(/%\h\h/n) { |escape| escape[1, 2].hex.chr }.force_encoding(Encoding::UTF_8))
    end
    private_class_method :percent_decoded

    # Recursively truncate values to reasonable sizes to avoid huge payloads, and
    # redact values whose key looks sensitive at any nesting level. A nil limit
    # cuts nothing.
    def self.truncate_value(value, max_str: 200, max_array: 20, max_hash_keys: 30)
      case value
      when String
        sanitized = sanitize_string(value)
        (max_str && sanitized.length > max_str) ? sanitized[0, max_str] + "…" : sanitized
      when Numeric, TrueClass, FalseClass, NilClass
        value
      when Array
        (max_array ? value[0, max_array] : value).map { |v| truncate_value(v, max_str: max_str, max_array: max_array, max_hash_keys: max_hash_keys) }
      when Hash
        entries = max_hash_keys ? value.to_a[0, max_hash_keys] : value.to_a
        entries.each_with_object({}) do |(k, v), memo|
          # Scrubbed first: the sensitive-key regex raises on a key that isn't
          # valid UTF-8, which would drop the whole params hash.
          k = sanitize_string(k) if k.is_a?(String)
          memo[k] = sensitive_key?(k) ? "[FILTERED]" : truncate_value(v, max_str: max_str, max_array: max_array, max_hash_keys: max_hash_keys)
        end
      else
        (max_str && value.to_s.length > max_str) ? value.to_s[0, max_str] + "…" : value.to_s
      end
    end

    # The domain the request was served on (request.host) — distinct from `host`,
    # which is the machine's OS hostname. Lets one app that answers on several
    # domains be sliced by domain in the dashboard. Port and userinfo are dropped;
    # value is lowercased so "Example.com" and "example.com" aren't two rows.
    # The id Rails gave the request (ActionDispatch::RequestId): the
    # X-Request-Id header it came in with, or one Rails generated. The response
    # carries it in the same header and, with config.log_tags, so do the
    # request's log lines. nil when the app runs without that middleware.
    def self.safe_request_id(data)
      request = data[:request]
      raw =
        if request.respond_to?(:request_id)
          request.request_id
        elsif data[:headers].respond_to?(:[])
          # Rails 6.0 doesn't pass the request.
          data[:headers]["action_dispatch.request_id"]
        end

      id = sanitize_string(raw)
      id.empty? ? nil : id[0, 255]
    rescue
      nil
    end

    def self.safe_request_host(data)
      normalize_request_host(raw_request_host(data))
    end

    # The host as the request reports it (ActionDispatch::Request#host when
    # there is a request) — read on the request thread, cleaned up later by
    # normalize_request_host.
    def self.raw_request_host(data)
      if data[:request] && data[:request].respond_to?(:host)
        data[:request].host
      elsif data[:headers]
        headers = data[:headers]
        if headers.respond_to?(:[])
          headers["HTTP_HOST"] || headers["Host"] || headers["host"]
        elsif headers.respond_to?(:env)
          headers.env && headers.env["HTTP_HOST"]
        end
      elsif data[:env].is_a?(Hash)
        data[:env]["HTTP_HOST"]
      end
    rescue
      nil
    end

    def self.normalize_request_host(raw)
      host = sanitize_string(raw)
      return "" if host.empty?

      # Strip any userinfo@ and a trailing :port so only the hostname remains.
      # Only a numeric trailing port is removed, so IPv6 literals ([::1]) survive.
      host = host.split("@").last.to_s
      host = host.sub(/:\d+\z/, "").downcase
      host[0, 255]
    rescue
      ""
    end

    # A hundred times as long in a super sample.
    def self.cut_user_agent(user_agent)
      DeadBro::SuperSample.cut(sanitize_string(user_agent), 201)
    end

    def self.safe_user_agent(data)
      begin
        # Prefer request object if available
        if data[:request]
          ua = nil
          if data[:request].respond_to?(:user_agent)
            ua = data[:request].user_agent
          elsif data[:request].respond_to?(:env)
            ua = data[:request].env && data[:request].env["HTTP_USER_AGENT"]
          end
          return cut_user_agent(ua)
        end

        # Fallback to headers object/hash if present in notification data
        if data[:headers]
          headers = data[:headers]
          if headers.respond_to?(:[])
            ua = headers["HTTP_USER_AGENT"] || headers["User-Agent"] || headers["user-agent"]
            return cut_user_agent(ua)
          elsif headers.respond_to?(:to_h)
            h = begin
              headers.to_h
            rescue
              {}
            end
            ua = h["HTTP_USER_AGENT"] || h["User-Agent"] || h["user-agent"]
            return cut_user_agent(ua)
          end
        end

        # Fallback to env hash if present in notification data
        if data[:env].is_a?(Hash)
          ua = data[:env]["HTTP_USER_AGENT"]
          return cut_user_agent(ua)
        end

        ""
      rescue
        ""
      end
    rescue
      ""
    end

    def self.memory_usage_mb
      DeadBro::MemoryHelpers.rss_mb
    rescue
      0
    end

    def self.gc_stats
      gc_stats_from(DeadBro::GcTracker.snapshot, live_slots)
    end

    # Read on its own: GcTracker.snapshot has it only under memory tracking.
    def self.live_slots
      GC.stat(:heap_live_slots)
    rescue
      0
    end

    # The gc_stats payload field, from a GcTracker snapshot. heap_sorted_pages
    # stays in for older backends; Ruby 3.4+ no longer reports it (0).
    def self.gc_stats_from(snapshot, heap_live_slots)
      return {} if snapshot.nil? || snapshot.empty?

      {
        count: (snapshot[:minor_gc_count] || 0) + (snapshot[:major_gc_count] || 0),
        heap_allocated_pages: snapshot[:heap_allocated_pages] || 0,
        heap_sorted_pages: snapshot[:heap_sorted_pages] || 0,
        heap_live_slots: heap_live_slots || 0,
        total_allocated_objects: snapshot[:total_allocated_objects] || 0
      }
    end

    # Number of SQL statements run during the request, query-cache hits included
    # (the same count as Rails' "ActiveRecord: …ms (N queries, M cached)" log
    # line). Summed from SqlSubscriber.stop_request_tracking's per-statement
    # aggregates, which count every query — the raw query list stops at
    # MAX_TRACKED_QUERIES. This used to read
    # ActiveRecord::Base.connection.query_cache.size: the number of distinct
    # cached SELECTs, an LRU capped at 100 since Rails 7.1, so every N+1 page
    # reported "100" — and it leased a DB connection on requests with no SQL.
    def self.sql_count(sql_queries)
      Array(sql_queries).sum { |agg| agg[:count].to_i }
    rescue
      0
    end

    # How many of sql_count were answered by the query cache, sent separately so
    # the dashboard can tell repeated cache hits from database round trips.
    def self.sql_cached_count(sql_queries)
      Array(sql_queries).sum { |agg| agg[:cached_count].to_i }
    rescue
      0
    end

    def self.cache_hits(data)
      if data[:cache_hits]
        data[:cache_hits]
      elsif defined?(Rails) && Rails.cache.respond_to?(:stats)
        begin
          Rails.cache.stats[:hits]
        rescue
          0
        end
      else
        0
      end
    rescue
      0
    end

    def self.cache_misses(data)
      if data[:cache_misses]
        data[:cache_misses]
      elsif defined?(Rails) && Rails.cache.respond_to?(:stats)
        begin
          Rails.cache.stats[:misses]
        rescue
          0
        end
      else
        0
      end
    rescue
      0
    end

    # The signed-in user's id when Warden (Devise) is in the stack. Reads
    # request.env (ActionDispatch::Http::Headers#env copies it) and checks for
    # nil instead of rescuing the NoMethodError that no Warden or nobody signed
    # in used to raise on every request.
    def self.extract_user_id(data)
      request = data[:request]
      env = request.env if request.respond_to?(:env)
      env ||= data[:headers].env if data[:headers].respond_to?(:env)
      warden = env["warden"] if env.is_a?(Hash)
      return nil unless warden

      user = warden.user
      user.id if user.respond_to?(:id)
    rescue
      nil
    end

    def self.normalize_error_message(msg)
      sanitize_string(msg)
        .gsub(/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i, "UUID")
        .gsub(/\b\d+\b/, "N")
        .gsub(/"[^"]*"/, '"?"')
        .gsub(/'[^']*'/, "'?'")
        .strip
    end

    def self.compute_error_fingerprint(exception)
      return nil unless exception
      top_frame = sanitize_string(Array(exception.backtrace).first).gsub(/:\d+:in /, ":N:in ")
      input = "#{exception.class.name}|#{normalize_error_message(exception.message)}|#{top_frame}"
      Digest::SHA256.hexdigest(input)[0, 16]
    rescue
      nil
    end

    def self.build_cause_chain(exception)
      return [] unless exception
      # A super sample gets a hundred times as many causes, each with a hundred times as
      # much of its message and backtrace.
      max_depth = DeadBro::SuperSample.limit(5)
      chain = []
      cause = exception.cause
      depth = 0
      while cause && depth < max_depth
        chain << {
          exception_class: cause.class.name,
          message: sanitize_string(DeadBro::SuperSample.cut(cause.message.to_s, 500)),
          backtrace_top: Array(cause.backtrace).first(DeadBro::SuperSample.limit(3)).map { |line| sanitize_string(line) }
        }
        cause = cause.cause
        depth += 1
      end
      chain
    rescue
      []
    end
  end
end
