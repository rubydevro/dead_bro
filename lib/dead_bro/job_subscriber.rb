# frozen_string_literal: true

begin
  require "active_support/notifications"
rescue LoadError
  # ActiveSupport not available
end

module DeadBro
  class JobSubscriber
    JOB_EVENT_NAME = "perform.active_job"

    # Keys whose values job arguments hide whatever the app's filter_parameters
    # say: the ones request params hide, and a bare "key", as from the start.
    SENSITIVE_ARGUMENT_RE = Regexp.union(DeadBro::Subscriber::SENSITIVE_SEGMENT_RE, /\Akey\z/i)

    def self.subscribe!(client: Client.new)
      # Snap GC state before the job runs so stop_request_tracking gets a valid diff
      ActiveSupport::Notifications.subscribe("perform_start.active_job") do |_name, _started, _finished, _unique_id, data|
        # A job that can't be sent starts no tracking at all (see start_job_decision).
        next unless start_job_decision(data[:job])

        # Picks the jobs sent as super samples.
        DeadBro::SuperSample.start_job(data[:job])
        DeadBro::GcTracker.start_request_tracking if defined?(DeadBro::GcTracker)
        DeadBro::ArObjectTracker.start_request_tracking if defined?(DeadBro::ArObjectTracker)
      rescue *DeadBro::CONTAINED_ERRORS
      end

      # Track job execution — success AND failure both land here. ActiveJob wraps
      # perform with `instrument(:perform) { super }` (see
      # ActiveJob::Instrumentation#instrument), and AS::Notifications.instrument
      # still runs its "finish" listeners (with :exception / :exception_object set
      # in the payload) when the block raises, then re-raises. There is no separate
      # "exception.active_job" event anywhere in Rails/ActiveJob — a prior version
      # of this file subscribed to one, so it never fired; the job wasn't dropped,
      # it fired *this* event and built status: "completed" unconditionally,
      # silently reporting every failing job as a success. Branching on
      # data[:exception_object] here is the only place a job failure can actually
      # be detected.
      #
      # Known gap: this only sees an exception that escapes perform_now uncaught.
      # ActiveJob::Base#perform_now (Execution) rescues internally and hands off to
      # rescue_with_handler — which is exactly what retry_on/discard_on/rescue_from
      # are built on (ActiveJob::Exceptions) — before Instrumentation's `super`
      # even returns. A handled retry or discard returns normally with no
      # exception attached, so perform.active_job still reports status:
      # "completed" for every handled attempt; only a retry_on job's final,
      # unhandled raise (attempts exhausted, no block given) is visible here.
      # Covering handled attempts would need separate instrumentation on
      # enqueue_retry.active_job / retry_stopped.active_job / discard.active_job.
      ActiveSupport::Notifications.subscribe(JOB_EVENT_NAME) do |name, started, finished, _unique_id, data|
        # It stays one until this block is left (see ensure), so what is built
        # for its payload here isn't cut either.
        super_sample = DeadBro::SuperSample.job?

        # Decided when the job started. false: the gem was disabled or backing
        # off then, so nothing was started for this job and there is nothing to
        # build or release. nil: no perform_start was seen for this job (a
        # backend that doesn't emit it, or an outer job whose inline inner job
        # took the slot), so it is decided here, as it always was.
        tracked = finish_job_decision(data[:job])
        if tracked == false
          heartbeat_if_not_tracking(client)
          next
        end

        begin
          # Also catches tracking turned off while the job ran: its payload
          # would only be dropped by Client#post_metric.
          unless DeadBro.configuration.tracking_enabled?
            heartbeat_if_not_tracking(client)
            drain_job_tracking
            next
          end

          job_class_name = data[:job].class.name
          if DeadBro.configuration.excluded_job?(job_class_name)
            drain_job_tracking
            next
          end
          # If exclusive_jobs is defined and not empty, only track matching jobs
          unless DeadBro.configuration.exclusive_job?(job_class_name)
            drain_job_tracking
            next
          end
        rescue
        end

        exception = data[:exception_object]
        has_error = !exception.nil?

        # Skip out via sampling before we build any payload — jobs can be chatty
        # enough that even the "cheap" stop/analyze work matters under load.
        # Errors always ship regardless of sampling, matching Subscriber's web path,
        # and so does a super sample.
        job_type_key = "#{job_class_name}#perform"
        unless has_error || super_sample || DeadBro.configuration.should_sample?(job_type_key)
          drain_job_tracking
          next
        end

        duration_ms = ((finished - started) * 1000.0).round(2)
        queue_duration_ms = job_queue_duration_ms(data[:job], started)

        # Ensure tracking was started (fallback if perform_start.active_job didn't fire)
        # This handles job backends that don't emit perform_start events
        unless DeadBro::SqlSubscriber.tracking_active?
          DeadBro.logger.clear
          Thread.current[DeadBro::TRACKING_START_TIME_KEY] = Time.now
          DeadBro::SqlSubscriber.start_request_tracking
          start_job_dependency_tracking
          DeadBro::DbConnectionSubscriber.start_request_tracking if defined?(DeadBro::DbConnectionSubscriber)
          DeadBro::WatchTracker.start_request_tracking if defined?(DeadBro::WatchTracker)
          if DeadBro.configuration.allocation_tracking_enabled && defined?(DeadBro::MemoryTrackingSubscriber)
            DeadBro::MemoryTrackingSubscriber.start_request_tracking
          else
            DeadBro::LightweightMemoryTracker.start_request_tracking if defined?(DeadBro::LightweightMemoryTracker)
          end
        end

        # Get SQL queries executed during this job
        sql_queries = DeadBro::SqlSubscriber.stop_request_tracking
        transaction_events = DeadBro::SqlSubscriber.last_transaction_events
        dependency_events = job_dependency_payload
        db_connection_stats = defined?(DeadBro::DbConnectionSubscriber) ? DeadBro::DbConnectionSubscriber.stop_request_tracking : {}
        gc_pressure = defined?(DeadBro::GcTracker) ? DeadBro::GcTracker.stop_request_tracking : {}
        ar_instantiation_count = defined?(DeadBro::ArObjectTracker) ? DeadBro::ArObjectTracker.stop_request_tracking : nil
        watch_events = defined?(DeadBro::WatchTracker) ? DeadBro::WatchTracker.stop_request_tracking : []

        # Stop memory tracking and get collected memory data
        if DeadBro.configuration.allocation_tracking_enabled && defined?(DeadBro::MemoryTrackingSubscriber)
          detailed_memory = DeadBro::MemoryTrackingSubscriber.stop_request_tracking
          memory_performance = DeadBro::MemoryTrackingSubscriber.analyze_memory_performance(detailed_memory)
          # Keep memory_events compact and user-friendly (no large raw arrays)
          memory_events = {
            memory_before: detailed_memory[:memory_before],
            memory_after: detailed_memory[:memory_after],
            duration_seconds: detailed_memory[:duration_seconds],
            allocations_count: (detailed_memory[:allocations] || []).length,
            memory_snapshots_count: (detailed_memory[:memory_snapshots] || []).length,
            large_objects_count: (detailed_memory[:large_objects] || []).length
          }
        else
          lightweight_memory = DeadBro::LightweightMemoryTracker.stop_request_tracking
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

        payload = {
          job_class: data[:job].class.name,
          job_id: data[:job].job_id,
          queue_name: data[:job].queue_name,
          arguments: job_arguments(data[:job]),
          started_at: started.utc.iso8601(3),
          duration_ms: duration_ms,
          queue_duration_ms: queue_duration_ms,
          db_connection_wait_ms: db_connection_stats[:wait_ms],
          db_connection_checkouts: db_connection_stats[:checkouts],
          gc_pressure: gc_pressure,
          ar_instantiation_count: ar_instantiation_count,
          status: has_error ? "failed" : "completed",
          sql_count: DeadBro::Subscriber.sql_count(sql_queries),
          sql_cached_count: DeadBro::Subscriber.sql_cached_count(sql_queries),
          sql_queries: sql_queries,
          transaction_events: transaction_events,
          rails_env: DeadBro.env,
          host: DeadBro.safe_hostname,
          process_kind: DeadBro.process_kind,
          memory_usage: memory_usage_mb,
          gc_stats: gc_stats,
          memory_events: memory_events,
          memory_performance: memory_performance,
          watch_events: watch_events,
          logs: DeadBro.logger.logs
        }.merge(dependency_events)
        payload[:super_sample] = true if super_sample

        if has_error
          payload[:exception_class] = exception.class.name
          message = DeadBro::SuperSample.cut(exception.message.to_s, 1000)
          backtrace = Array(exception.backtrace).first(DeadBro::SuperSample.limit(50))
          payload[:message] = DeadBro::Sanitizer.string(message)
          payload[:backtrace] = backtrace.map { |line| DeadBro::Sanitizer.string(line) }
          payload[:fingerprint] = DeadBro::Subscriber.compute_error_fingerprint(exception)
          payload[:cause_chain] = DeadBro::Subscriber.build_cause_chain(exception)
          payload[:error] = true
        end

        # force: true — errors always ship, bypassing sampling by design; for
        # completions the sampling decision above already accounted for any
        # per-job-type override, so client#post_metric must not re-roll it globally.
        client.post_metric(event_name: name, payload: payload, force: true)
      rescue *DeadBro::CONTAINED_ERRORS
        # Anything raised here would fail the host's job (see
        # DeadBro::CONTAINED_ERRORS) — drop this job's metrics instead. Jobs have
        # no Rack middleware to reset thread-locals afterwards, so drain here.
        drain_job_tracking
      ensure
        # A job run inside a tracked request leaves the request's recording on.
        DeadBro::RailsLogs.stop unless Thread.current[DeadBro::SqlTrackingMiddleware::TRACKED_KEY]
        DeadBro::SuperSample.finish_job
      end
    rescue
      # Never raise from instrumentation install
    end

    # The decision start_job_decision made for the job a thread is running.
    JOB_DECISION_KEY = :dead_bro_job_decision

    # Whether this job is tracked, decided once when it starts: only while the
    # gem is enabled and not backing off (Configuration#tracking_enabled?).
    # Client#post_metric drops everything otherwise, errors and super samples
    # included, so a job that starts then records no SQL, dependencies,
    # memory or GC data, and its payload (job arguments and all) is never
    # built. Both perform_start listeners ask (JobSqlTrackingMiddleware first);
    # the first one decides and the other gets the same answer.
    #
    # Sampling is not part of it: a sampled-out job that raises is still sent,
    # with the SQL that led up to the error, so its tracking has to run. It is
    # rolled when the job finishes, before anything is built for its payload.
    def self.start_job_decision(job)
      decision = Thread.current[JOB_DECISION_KEY]
      return decision[1] if decision && decision[0].equal?(job)

      tracked = DeadBro.configuration.tracking_enabled?
      Thread.current[JOB_DECISION_KEY] = [job, tracked]
      tracked
    rescue *DeadBro::CONTAINED_ERRORS
      false
    end

    # The decision made when this job started, cleared for the next job: true,
    # false, or nil when none was made for it.
    def self.finish_job_decision(job)
      decision = Thread.current[JOB_DECISION_KEY]
      return nil unless decision && decision[0].equal?(job)

      Thread.current[JOB_DECISION_KEY] = nil
      decision[1]
    rescue *DeadBro::CONTAINED_ERRORS
      nil
    end

    # While the gem is disabled remotely or backing off, a heartbeat at most
    # once a minute lets the backend's next response turn tracking back on, as
    # the request subscriber does: a process that only runs jobs would otherwise
    # stay off, or wait out the whole back-off after the limit is lifted.
    def self.heartbeat_if_not_tracking(client)
      return if DeadBro.configuration.tracking_enabled?
      client.post_heartbeat if DeadBro.configuration.heartbeat_due?
    rescue *DeadBro::CONTAINED_ERRORS
    end

    # Release job-side thread-local tracking state when we've decided not to
    # build a payload (excluded job / sampled out). Matches Subscriber.drain_request_tracking.
    def self.drain_job_tracking
      # wait_for_explains: false — result is discarded, don't block on pending plans.
      # stop_request_tracking also pops the transaction-events stack (see its comment).
      DeadBro::SqlSubscriber.stop_request_tracking(wait_for_explains: false) if defined?(DeadBro::SqlSubscriber)
      Thread.current[:dead_bro_http_events] = nil
      DeadBro::CacheSubscriber.stop_request_tracking if defined?(DeadBro::CacheSubscriber)
      DeadBro::RedisSubscriber.stop_request_tracking if defined?(DeadBro::RedisSubscriber)
      DeadBro::ElasticsearchSubscriber.stop_request_tracking if defined?(DeadBro::ElasticsearchSubscriber)
      DeadBro::ViewRenderingSubscriber.stop_request_tracking if defined?(DeadBro::ViewRenderingSubscriber)
      DeadBro::DbConnectionSubscriber.stop_request_tracking if defined?(DeadBro::DbConnectionSubscriber)
      DeadBro::GcTracker.stop_request_tracking if defined?(DeadBro::GcTracker)
      DeadBro::ArObjectTracker.stop_request_tracking if defined?(DeadBro::ArObjectTracker)
      DeadBro::LightweightMemoryTracker.stop_request_tracking if defined?(DeadBro::LightweightMemoryTracker)
      if DeadBro.configuration.allocation_tracking_enabled && defined?(DeadBro::MemoryTrackingSubscriber)
        DeadBro::MemoryTrackingSubscriber.stop_request_tracking
      end
      DeadBro::WatchTracker.stop_request_tracking if defined?(DeadBro::WatchTracker)
    rescue
      # Best effort
    end

    # Start HTTP/Redis/cache/view/Elasticsearch tracking for job backends that never
    # emit perform_start.active_job (so JobSqlTrackingMiddleware didn't run). Mirrors the
    # dependency tracking the middleware normally arms — see its comment for why each
    # thread-local must be initialized before its subscriber will record anything.
    def self.start_job_dependency_tracking
      Thread.current[:dead_bro_http_events] = []
      DeadBro::CacheSubscriber.start_request_tracking if defined?(DeadBro::CacheSubscriber)
      DeadBro::RedisSubscriber.start_request_tracking if defined?(DeadBro::RedisSubscriber)
      DeadBro::ElasticsearchSubscriber.start_request_tracking if defined?(DeadBro::ElasticsearchSubscriber)
      DeadBro::ViewRenderingSubscriber.start_request_tracking if defined?(DeadBro::ViewRenderingSubscriber)
    rescue
    end

    # Snapshot and clear the per-job dependency events, returning the payload slice that
    # mirrors what the web Subscriber sends. These feed the performance breakdown (the app
    # derives http/redis/es duration columns from them) and the trace timeline.
    def self.job_dependency_payload
      http_outgoing = Thread.current[:dead_bro_http_events] || []
      Thread.current[:dead_bro_http_events] = nil
      cache_events = defined?(DeadBro::CacheSubscriber) ? DeadBro::CacheSubscriber.stop_request_tracking : []
      redis_events = defined?(DeadBro::RedisSubscriber) ? DeadBro::RedisSubscriber.stop_request_tracking : []
      elasticsearch_events = defined?(DeadBro::ElasticsearchSubscriber) ? DeadBro::ElasticsearchSubscriber.stop_request_tracking : []
      view_events = defined?(DeadBro::ViewRenderingSubscriber) ? DeadBro::ViewRenderingSubscriber.stop_request_tracking : []
      view_performance = defined?(DeadBro::ViewRenderingSubscriber) ? DeadBro::ViewRenderingSubscriber.analyze_view_performance(view_events) : {}

      {
        http_outgoing: http_outgoing,
        cache_events: cache_events,
        redis_events: redis_events,
        elasticsearch_events: elasticsearch_events,
        view_events: view_events,
        view_performance: view_performance,
        view_runtime_ms: sum_view_runtime_ms(view_events)
      }
    rescue
      {}
    end

    def self.sum_view_runtime_ms(view_events)
      return nil unless view_events.is_a?(Array) && view_events.any?
      view_events.sum do |e|
        next 0 unless e.is_a?(Hash)
        (e[:total_duration_ms] || e["total_duration_ms"] || e[:duration_ms] || e["duration_ms"] || 0).to_f
      end.round(2)
    rescue
      nil
    end

    # A job class that keeps its arguments out of the app's logs
    # (log_arguments = false) keeps them out of DeadBro too: each is sent as
    # "[FILTERED]", so only their number shows.
    def self.job_arguments(job)
      arguments = job.arguments
      job_class = job.class
      if job_class.respond_to?(:log_arguments?) && !job_class.log_arguments?
        return arguments.is_a?(Array) ? arguments.first(DeadBro::SuperSample.limit(10)).map { "[FILTERED]" } : []
      end

      safe_arguments(arguments)
    rescue
      []
    end

    private

    def self.job_queue_duration_ms(job, perform_started)
      enqueued_at = job.enqueued_at
      return nil if enqueued_at.nil?

      enqueued_time = enqueued_at.is_a?(Time) ? enqueued_at : Time.parse(enqueued_at.to_s)
      diff_ms = ((perform_started - enqueued_time) * 1000.0).round(2)
      diff_ms >= 0 ? diff_ms : nil
    rescue
      nil
    end

    def self.safe_arguments(arguments)
      return [] unless arguments.is_a?(Array)

      # Hashes, also inside arrays, hide the values of sensitive keys at any
      # depth: the keys the app's filter_parameters name, as in its own logs,
      # and SENSITIVE_ARGUMENT_RE.
      filter = DeadBro.parameter_filter

      # Limit and sanitize job arguments. Strings are scrubbed to valid UTF-8 here
      # so one binary argument doesn't send the payload down the client's slow retry path.
      # A super sample's arguments are filtered the same way, with a hundred times the room.
      arguments.first(DeadBro::SuperSample.limit(10)).map do |arg|
        case arg
        when String
          DeadBro::SuperSample.cut(DeadBro::Sanitizer.string(arg), 200, "...")
        when Hash
          limited = arg.first(DeadBro::SuperSample.limit(20)).to_h
          DeadBro::Subscriber.redact_sensitive(DeadBro::Sanitizer.deep(limited), filter, pattern: SENSITIVE_ARGUMENT_RE)
        when Array
          limited = arg.first(DeadBro::SuperSample.limit(5))
          DeadBro::Subscriber.redact_sensitive(DeadBro::Sanitizer.deep(limited), filter, pattern: SENSITIVE_ARGUMENT_RE)
        else
          # Checked here rather than in a `when`: in an app without
          # ActiveRecord the constant raised and every argument was lost.
          if defined?(::ActiveRecord::Base) && arg.is_a?(::ActiveRecord::Base)
            # Handle ActiveRecord objects safely
            "#{arg.class.name}##{begin
              arg.id
            rescue
              "unknown"
            end}"
          else
            # Convert to string and truncate, but avoid object inspection
            DeadBro::SuperSample.cut(DeadBro::Sanitizer.string(arg), 200, "...")
          end
        end
      end
    rescue
      []
    end

    def self.memory_usage_mb
      DeadBro::MemoryHelpers.rss_mb
    rescue
      0
    end

    def self.gc_stats
      if defined?(GC) && GC.respond_to?(:stat)
        stats = GC.stat
        {
          count: stats[:count] || 0,
          heap_allocated_pages: stats[:heap_allocated_pages] || 0,
          heap_sorted_pages: stats[:heap_sorted_pages] || 0,
          heap_live_slots: stats[:heap_live_slots] || 0,
          total_allocated_objects: stats[:total_allocated_objects] || 0
        }
      else
        {}
      end
    rescue
      {}
    end
  end
end
