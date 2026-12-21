# frozen_string_literal: true

begin
  require "rails/railtie"
rescue LoadError
  # Rails not available, skip railtie definition
end

# Only define Railtie if Rails is available
if defined?(Rails) && defined?(Rails::Railtie)
  module DeadBro
    class Railtie < ::Rails::Railtie
      initializer "dead_bro.subscribe" do |app|
        app.config.after_initialize do
          # Use the shared Client instance for all subscribers
          shared_client = DeadBro.client

          DeadBro::Subscriber.subscribe!(client: shared_client)
          # Install outgoing HTTP instrumentation
          require "dead_bro/http_instrumentation"
          DeadBro::HttpInstrumentation.install!(client: shared_client)

          # Install SQL query tracking
          require "dead_bro/sql_subscriber"
          DeadBro::SqlSubscriber.subscribe!

          # Install Rails cache tracking
          require "dead_bro/cache_subscriber"
          DeadBro::CacheSubscriber.subscribe!

          # Install Redis tracking (if Redis-related events are present)
          require "dead_bro/redis_subscriber"
          DeadBro::RedisSubscriber.subscribe!

          # Install Elasticsearch / OpenSearch tracking
          require "dead_bro/elasticsearch_subscriber"
          DeadBro::ElasticsearchSubscriber.subscribe!

          # Install DB connection pool wait tracking
          require "dead_bro/db_connection_subscriber"
          DeadBro::DbConnectionSubscriber.install!

          # Install ActiveRecord object instantiation tracking
          require "dead_bro/ar_object_tracker"
          DeadBro::ArObjectTracker.subscribe!

          # Install per-phase allocation attribution. Listeners are cheap and
          # no-op unless a request opts in (gated on memory_tracking_enabled).
          require "dead_bro/memory_phase_tracker"
          DeadBro::MemoryPhaseTracker.subscribe!

          # Install view rendering tracking
          require "dead_bro/view_rendering_subscriber"
          DeadBro::ViewRenderingSubscriber.subscribe!(client: shared_client)

          # Install the span tree (controller action and view spans; the
          # middleware spans come from the probes installed below)
          require "dead_bro/span_tracker"
          DeadBro::SpanTracker.subscribe!

          # Install lightweight memory tracking (default)
          require "dead_bro/lightweight_memory_tracker"
          require "dead_bro/memory_leak_detector"
          DeadBro::MemoryLeakDetector.initialize_history

          # Install detailed memory + allocation-source tracking only if
          # enabled. This is also where `objspace` gets loaded (via the
          # sampler), so the heavyweight extension stays off the default path.
          if DeadBro.configuration.allocation_tracking_enabled
            require "dead_bro/memory_tracking_subscriber"
            DeadBro::MemoryTrackingSubscriber.subscribe!(client: shared_client)
            require "dead_bro/allocation_source_sampler"
          end

          # Install job tracking if ActiveJob is available
          if defined?(ActiveJob)
            require "dead_bro/job_subscriber"
            require "dead_bro/job_sql_tracking_middleware"
            DeadBro::JobSqlTrackingMiddleware.subscribe!
            DeadBro::JobSubscriber.subscribe!(client: shared_client)
          end

          # Native Sidekiq::Job classes, which never go through ActiveJob.
          require "dead_bro/sidekiq_server_middleware"
          DeadBro::SidekiqServerMiddleware.install!

          # Always start the monitor thread. It wakes every 60s but collects
          # and posts only when the client would send the stats (an API key,
          # monitor_enabled on), so the backend can toggle monitoring on/off
          # mid-process.
          require "dead_bro/monitor"
          DeadBro.monitor = DeadBro::Monitor.new(client: shared_client)
          DeadBro.monitor.start
        rescue
          # Never raise in Railtie init
        end
      end

      # Insert Rack middleware early enough to observe uncaught exceptions
      initializer "dead_bro.middleware" do |app|
        require "dead_bro/error_middleware"

        # Use the shared Client instance for the middleware
        shared_client = DeadBro.client

        if defined?(::ActionDispatch::DebugExceptions)
          app.config.middleware.insert_before(::ActionDispatch::DebugExceptions, ::DeadBro::ErrorMiddleware, shared_client)
        elsif defined?(::ActionDispatch::ShowExceptions)
          app.config.middleware.insert_before(::ActionDispatch::ShowExceptions, ::DeadBro::ErrorMiddleware, shared_client)
        else
          app.config.middleware.use(::DeadBro::ErrorMiddleware, shared_client)
        end
      rescue
        # Never raise in Railtie init
      end

      # Time every middleware and the router for the span tree. Railtie
      # initializers run before the application's build_middleware_stack, so
      # the probes are in place when Rails builds the stack.
      initializer "dead_bro.middleware_probes" do
        require "dead_bro/span_tracker"
        require "dead_bro/middleware_probe"
        DeadBro::MiddlewareProbe.install!
      rescue
        # Never raise in Railtie init
      end

      # Insert SQL tracking middleware
      initializer "dead_bro.sql_tracking_middleware" do |app|
        require "dead_bro/sql_tracking_middleware"
        # Loaded now: it and the job subscriber call it in an ensure, where a failed load would reach the app.
        require "dead_bro/rails_logs"
        app.config.middleware.use(::DeadBro::SqlTrackingMiddleware)
      rescue
        # Never raise in Railtie init
      end
    end
  end
end
