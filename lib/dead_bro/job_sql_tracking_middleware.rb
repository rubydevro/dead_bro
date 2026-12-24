# frozen_string_literal: true

module DeadBro
  class JobSqlTrackingMiddleware
    def self.subscribe!
      # Start SQL tracking when a job begins - use the start event, not the complete event
      ActiveSupport::Notifications.subscribe("perform_start.active_job") do |name, started, finished, _unique_id, data|
        # Nothing is tracked for a job that isn't sent: the gem disabled
        # (tracking turned off in the dashboard) or backing off, the job
        # excluded, or sampled out.
        next unless DeadBro::JobSubscriber.start_job_decision(data[:job], data[:job].class.name)

        start_tracking
      rescue *DeadBro::CONTAINED_ERRORS
      end
    rescue
      # Never raise from instrumentation install
    end

    # Arms every per-job tracker, for a job start_job_decision said is tracked.
    # Also called by SidekiqServerMiddleware for native Sidekiq jobs, which
    # never emit perform_start.active_job.
    def self.start_tracking
      # Clear logs for this job
      DeadBro.logger.clear

      # Record what the job logs through Rails.logger (off unless the app's
      # rails_logs_enabled setting is on)
      DeadBro::RailsLogs.start

      # Set tracking start time once for all subscribers (before starting any tracking)
      Thread.current[DeadBro::TRACKING_START_TIME_KEY] = Time.now

      DeadBro::SqlSubscriber.start_request_tracking

      # Start dependency tracking so HTTP / Redis / cache / view / Elasticsearch time
      # spent inside the job is captured — mirrors the web SqlTrackingMiddleware. Each
      # of those subscribers only records when its thread-local has been initialized;
      # without this, they silently drop every event during a job and all that time
      # collapses into the "Active Job" residual of the performance breakdown.
      Thread.current[:dead_bro_http_events] = []
      DeadBro::CacheSubscriber.start_request_tracking if defined?(DeadBro::CacheSubscriber)
      DeadBro::RedisSubscriber.start_request_tracking if defined?(DeadBro::RedisSubscriber)
      DeadBro::ElasticsearchSubscriber.start_request_tracking if defined?(DeadBro::ElasticsearchSubscriber)
      DeadBro::ViewRenderingSubscriber.start_request_tracking if defined?(DeadBro::ViewRenderingSubscriber)

      # Start lightweight memory tracking for this job
      if defined?(DeadBro::LightweightMemoryTracker)
        DeadBro::LightweightMemoryTracker.start_request_tracking
      end

      # Start detailed memory tracking when allocation tracking is enabled
      if DeadBro.configuration.allocation_tracking_enabled && defined?(DeadBro::MemoryTrackingSubscriber)
        DeadBro::MemoryTrackingSubscriber.start_request_tracking
      end

      # Start DB connection pool wait tracking
      if defined?(DeadBro::DbConnectionSubscriber)
        DeadBro::DbConnectionSubscriber.start_request_tracking
      end

      DeadBro::WatchTracker.start_request_tracking if defined?(DeadBro::WatchTracker)
    rescue *DeadBro::CONTAINED_ERRORS
      # Never raise into the job
    end
  end
end
