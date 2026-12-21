# frozen_string_literal: true

require_relative "dead_bro/version"

module DeadBro
  autoload :Configuration, "dead_bro/configuration"
  autoload :Client, "dead_bro/client"
  autoload :Dispatcher, "dead_bro/dispatcher"
  autoload :FdPressure, "dead_bro/fd_pressure"
  autoload :CircuitBreaker, "dead_bro/circuit_breaker"
  autoload :Collectors, "dead_bro/collectors"
  autoload :Subscriber, "dead_bro/subscriber"
  autoload :SqlSubscriber, "dead_bro/sql_subscriber"
  autoload :SqlObfuscator, "dead_bro/sql_obfuscator"
  autoload :SqlTrackingMiddleware, "dead_bro/sql_tracking_middleware"
  autoload :CacheSubscriber, "dead_bro/cache_subscriber"
  autoload :RedisSubscriber, "dead_bro/redis_subscriber"
  autoload :ElasticsearchSubscriber, "dead_bro/elasticsearch_subscriber"
  autoload :ViewRenderingSubscriber, "dead_bro/view_rendering_subscriber"
  autoload :MemoryTrackingSubscriber, "dead_bro/memory_tracking_subscriber"
  autoload :MemoryLeakDetector, "dead_bro/memory_leak_detector"
  autoload :LightweightMemoryTracker, "dead_bro/lightweight_memory_tracker"
  autoload :GcTracker, "dead_bro/gc_tracker"
  autoload :MemoryPhaseTracker, "dead_bro/memory_phase_tracker"
  autoload :AllocationSourceSampler, "dead_bro/allocation_source_sampler"
  autoload :ArObjectTracker, "dead_bro/ar_object_tracker"
  autoload :CpuTracker, "dead_bro/cpu_tracker"
  autoload :MemoryHelpers, "dead_bro/memory_helpers"
  autoload :JobSubscriber, "dead_bro/job_subscriber"
  autoload :JobSqlTrackingMiddleware, "dead_bro/job_sql_tracking_middleware"
  autoload :SidekiqServerMiddleware, "dead_bro/sidekiq_server_middleware"
  autoload :Monitor, "dead_bro/monitor"
  autoload :MemoryDetails, "dead_bro/memory_details"
  autoload :Logger, "dead_bro/logger"
  autoload :RailsLogs, "dead_bro/rails_logs"
  autoload :WatchTracker, "dead_bro/watch_tracker"
  autoload :SpanTracker, "dead_bro/span_tracker"
  autoload :SuperSample, "dead_bro/super_sample"
  autoload :MiddlewareProbe, "dead_bro/middleware_probe"
  autoload :Sanitizer, "dead_bro/sanitizer"
  autoload :EventBuffer, "dead_bro/event_buffer"
  autoload :Secrets, "dead_bro/secrets"
  begin
    require "dead_bro/railtie"
  rescue LoadError
  end

  class Error < StandardError; end

  # What DeadBro code running inside the host's request or job — notification
  # callbacks, middleware — rescues so it can never fail the host. Rails re-raises
  # a notification listener's exception into the instrumented block, so a raise
  # in a process_action callback turns the host's 200 into a 500.
  #
  # Deliberately not Exception: an asynchronous interrupt that happens to land
  # while our code runs (Timeout, Rack::Timeout, Sidekiq::Shutdown, Interrupt)
  # must still reach the host, or its timeout/shutdown handling silently stops
  # working. These are the errors our own code can raise synchronously.
  #
  # One gap remains: Timeout.timeout(sec, SomeStandardError) delivers a
  # StandardError, so it is swallowed if it fires mid-callback — as it would be
  # by any `rescue => e` in the host's own code, on every Ruby. Plain
  # Timeout.timeout(sec) is not affected. Rescuing Exception wouldn't close that
  # gap; it would only open the ones above.
  CONTAINED_ERRORS = [StandardError, ScriptError, SystemStackError].freeze

  # Returned by DeadBro.analyze. sql_queries is intentionally omitted from
  # inspect/to_s/pretty_print to avoid bloating console output.
  # Access it explicitly via .sql_queries.
  class AnalysisResult
    attr_reader :label, :total_time_ms, :sql_count, :sql_time_ms,
                :sql_queries, :memory_before_mb, :memory_after_mb,
                :memory_delta_mb, :memory_details, :verbose

    def initialize(label:, total_time_ms:, sql_count:, sql_time_ms:, sql_queries:,
                   memory_before_mb:, memory_after_mb:, memory_delta_mb:,
                   memory_details:, verbose:)
      @label = label
      @total_time_ms = total_time_ms
      @sql_count = sql_count
      @sql_time_ms = sql_time_ms
      @sql_queries = sql_queries
      @memory_before_mb = memory_before_mb
      @memory_after_mb = memory_after_mb
      @memory_delta_mb = memory_delta_mb
      @memory_details = memory_details
      @verbose = verbose
    end

    def inspect
      "#<DeadBro::AnalysisResult label=#{label.inspect} total_time_ms=#{total_time_ms} " \
        "sql_count=#{sql_count} sql_time_ms=#{sql_time_ms} " \
        "memory_before_mb=#{memory_before_mb} memory_after_mb=#{memory_after_mb} " \
        "memory_delta_mb=#{memory_delta_mb}>"
    end

    alias_method :to_s, :inspect

    def most_queries
      sql_queries.max_by(5) { |q| q[:count] }
    end

    def longest_queries
      sql_queries.max_by(5) { |q| q[:total_time_ms] }
    end

    def pretty_print(pp)
      pp.text(inspect)
    end

    def [](key)
      public_send(key)
    rescue NoMethodError
      nil
    end
  end

  def self.configure
    yield configuration
  end

  def self.configuration
    @configuration ||= Configuration.new
  end

  def self.reset_configuration!
    @configuration = nil
    @client = nil
  end

  # Returns a shared Client instance for use across the application
  def self.client
    @client ||= Client.new
  end

  # Returns a process-stable deploy identifier used when none is configured.
  # Memoized per-Ruby process to avoid generating a new UUID per request.
  def self.process_deploy_id
    @process_deploy_id ||= begin
      require "securerandom"
      SecureRandom.uuid
    end
  end

  # Returns the logger instance for storing and retrieving log messages
  def self.logger
    @logger ||= Logger.new
  end

  # Returns the current environment (Rails.env or ENV fallback)
  def self.env
    return ENV["DEADBRO_ENV"] if ENV["DEADBRO_ENV"].present?
    if defined?(Rails) && Rails.respond_to?(:env)
      Rails.env
    else
      ENV["RACK_ENV"] || ENV["RAILS_ENV"] || "development"
    end
  rescue
    "development"
  end

  # OS hostname for identifying which machine handled a request, job, or metric.
  def self.safe_hostname
    require "socket"
    Socket.gethostname
  rescue
    "unknown"
  end

  # The app's config.filter_parameters as an ActiveSupport::ParameterFilter,
  # so that what the app hides from its own logs stays out of DeadBro too.
  # Controller params arrive filtered by Rails (request.filtered_parameters);
  # job arguments and what ErrorMiddleware reads from the Rack request don't.
  # ErrorMiddleware passes the request's own list instead
  # (env["action_dispatch.parameter_filter"]).
  #
  # nil outside Rails, with no filters, or without ActiveSupport's
  # ParameterFilter. Any other error is raised, so that callers drop the
  # values rather than send them unfiltered.
  def self.parameter_filter(filters = nil)
    filters = app_filter_parameters unless filters.is_a?(Array)
    return nil if filters.nil? || filters.empty?

    # Kept until the list changes: building one per job costs more than
    # comparing the lists.
    cached = @parameter_filter
    return cached[1] if cached && cached[0] == filters

    require "active_support/parameter_filter"
    filter = ::ActiveSupport::ParameterFilter.new(filters)
    @parameter_filter = [filters.dup, filter]
    filter
  rescue LoadError
    nil
  end

  # The app's config.filter_parameters as it wrote them (SqlObfuscator reads
  # column names by them); nil outside Rails.
  def self.app_filter_parameters
    return nil unless defined?(::Rails) && ::Rails.respond_to?(:application)

    config = ::Rails.application&.config
    filters = config.filter_parameters if config.respond_to?(:filter_parameters)
    filters.is_a?(Array) ? filters : nil
  end

  def self.process_kind
    @process_kind ||= begin
      fingerprint = "#{$PROGRAM_NAME} #{process_command_line}".downcase
      case
      when fingerprint.match?(/sidekiq|good_job|solid_queue|delayed_job/) then "worker"
      when fingerprint.match?(/puma|passenger|unicorn|falcon/)            then "web"
      when fingerprint.include?("console")                                then "console"
      when fingerprint.include?("rake")                                   then "task"
      else "app"
      end
    end
  rescue
    "app"
  end

  def self.process_command_line
    # /proc/self/cmdline is Linux-only; on macOS/Windows the fallback to
    # $PROGRAM_NAME is used, which may miss some process fingerprints (e.g.
    # a Sidekiq invocation that uses a wrapper script).
    File.readable?("/proc/self/cmdline") ? File.read("/proc/self/cmdline").tr("\0", " ").strip : $PROGRAM_NAME.to_s
  rescue
    $PROGRAM_NAME.to_s
  end

  # Returns the monitor instance
  def self.monitor
    @monitor
  end

  # Sets the monitor instance
  def self.monitor=(monitor)
    @monitor = monitor
  end

  # Manually report a rescued exception to the DeadBro backend.
  #
  # Call this from any rescue block to track an error even when your app
  # handles it gracefully and doesn't re-raise.
  #
  # Usage:
  #   begin
  #     charge_card(user)
  #   rescue Stripe::CardError => e
  #     DeadBro.track(e, user_id: current_user.id, plan: "pro")
  #     render json: { error: "Card declined" }, status: 422
  #   end
  #
  # Any keyword arguments are forwarded as a :context hash in the payload.
  def self.track(error, **context)
    return unless error.is_a?(Exception)

    begin
      exception_class = error.class.name.to_s
      event_name = exception_class.empty? ? "exception.tracked" : exception_class

      payload = {
        exception_class: exception_class,
        message: error.message.to_s[0, 1000],
        backtrace: Array(error.backtrace).first(50),
        occurred_at: Process.clock_gettime(Process::CLOCK_REALTIME).to_i, # report time, not raise time
        tracked: true,
        rails_env: env,
        app: begin
               if defined?(Rails) && Rails.respond_to?(:application)
                 Rails.application.class.module_parent_name
               else
                 ""
               end
             rescue StandardError
               ""
             end,
        pid: Process.pid,
        logs: begin
          logger.logs
        rescue StandardError
          []
        end
      }

      # Copied now: the payload is encoded later, on the dispatcher, and the
      # caller may keep changing what it passed in.
      payload[:context] = DeadBro::Sanitizer.deep(context) unless context.empty?

      client.post_metric(event_name: event_name, payload: payload, force: true)
    rescue StandardError => _e
      # Never let APM reporting interfere with the host app
    end

    nil
  end

  # Shared constant for tracking start time (used by all subscribers)
  TRACKING_START_TIME_KEY = :dead_bro_tracking_start_time
  MAX_TRACKING_DURATION_SECONDS = 3600 # 1 hour

  # Analyze a block of code by tracking its runtime, SQL queries, and memory usage.
  #
  # Usage:
  #   DeadBro.analyze("load users") do
  #     User.where(active: true).to_a
  #   end
  #
  # This will print a summary to the console (or Rails logger) including:
  # - total time the block took
  # - number of SQL queries executed
  # - total SQL time
  # - breakdown of distinct SQL query patterns (count and total time)
  # - memory before/after and delta
  # - when detailed memory tracking is enabled, GC and allocation stats
  #
  # The return value is a DeadBro::AnalysisResult struct. sql_queries is omitted from
  # inspect/to_s but accessible via .sql_queries. Other members:
  # - :label
  # - :total_time_ms
  # - :sql_count
  # - :sql_time_ms
  # - :sql_queries (array of distinct query patterns with counts and timings)
  # - :memory_before_mb
  # - :memory_after_mb
  # - :memory_delta_mb
  # - :memory_details (detailed GC/allocation stats when available)
  def self.analyze(label = nil, verbose: false)
    raise ArgumentError, "DeadBro.analyze requires a block" unless block_given?

    label ||= "block"

    # Lower Rails log level to DEBUG and enable ActiveRecord verbose_query_logs
    # so Rails' own SQL logging (including ↳ caller frames) is visible.
    original_log_level = nil
    original_verbose_query_logs = nil
    if verbose
      begin
        if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger.respond_to?(:level)
          original_log_level = Rails.logger.level
          Rails.logger.level = 0 # Logger::DEBUG
        end
      rescue
      end
      begin
        if defined?(ActiveRecord) && ActiveRecord.respond_to?(:verbose_query_logs)
          original_verbose_query_logs = ActiveRecord.verbose_query_logs
          ActiveRecord.verbose_query_logs = true
        end
      rescue
      end
    end

    # Capture baseline memory stats — config-independent, analyze is debug-only.
    gc_before = begin; GC.stat; rescue; {}; end
    memory_before_mb = begin; DeadBro::MemoryHelpers.rss_mb; rescue; 0.0; end
    object_counts_before = begin
      defined?(ObjectSpace) && ObjectSpace.respond_to?(:count_objects) ? ObjectSpace.count_objects.dup : {}
    rescue; {}; end

    # Local SQL tracking just for this block.
    # We subscribe directly to ActiveSupport::Notifications instead of relying
    # on DeadBro's global SqlSubscriber tracking so we don't interfere with or
    # depend on request/job instrumentation.
    current_thread = Thread.current
    local_sql_queries = []
    sql_notification_subscription = nil

    begin
      if defined?(ActiveSupport) && defined?(ActiveSupport::Notifications)
        # Ensure SqlSubscriber is loaded so SQL_EVENT_NAME is defined
        event_name = DeadBro::SqlSubscriber::SQL_EVENT_NAME

        sql_notification_subscription =
          ActiveSupport::Notifications.subscribe(event_name) do |_name, started, finished, _id, data|
            # Only count queries executed on this thread and skip schema queries
            next unless Thread.current == current_thread
            next if data[:name] == "SCHEMA"

            duration_ms = begin
              ((finished - started) * 1000.0).round(2)
            rescue
              0.0
            end

            raw_sql = data[:sql].to_s
            # Normalize SQL so identical logical queries group together
            normalized_sql = begin
              sql = DeadBro::SqlSubscriber.sanitize_sql(raw_sql, data[:connection])
              # Collapse whitespace
              sql = sql.gsub(/\s+/, " ").strip
              # Normalize numeric literals and quoted strings to '?'
              sql = sql.gsub(/=\s*\d+(\.\d+)?/i, "= ?")
              sql = sql.gsub(/=\s*'[^']*'/i, "= ?")
              sql
            rescue
              raw_sql.to_s.strip
            end

            query_type = begin
              raw_sql.strip.split.first.to_s.upcase
            rescue
              "SQL"
            end

            local_sql_queries << {duration_ms: duration_ms, sql: normalized_sql, query_type: query_type}
          rescue *DeadBro::CONTAINED_ERRORS
          end
      end
    rescue
      sql_notification_subscription = nil
    end

    block_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    error = nil

    begin
      yield
    rescue => e
      error = e
    ensure
      # Restore Rails log level before any output
      begin
        if verbose && original_log_level
          Rails.logger.level = original_log_level
        end
      rescue
      end
      begin
        if verbose && !original_verbose_query_logs.nil?
          ActiveRecord.verbose_query_logs = original_verbose_query_logs
        end
      rescue
      end

      # Always unsubscribe our local SQL subscriber
      begin
        if sql_notification_subscription && defined?(ActiveSupport) && defined?(ActiveSupport::Notifications)
          ActiveSupport::Notifications.unsubscribe(sql_notification_subscription)
        end
      rescue
      end

      total_time_ms = begin
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - block_start
        (elapsed * 1000.0).round(2)
      rescue
        0.0
      end

      # Aggregate SQL metrics from our local subscription
      sql_count = local_sql_queries.length
      sql_time_ms = local_sql_queries.sum { |q| (q[:duration_ms] || 0.0).to_f }.round(2)

      # Group SQL queries by normalized pattern to show frequency and cost
      query_signatures = Hash.new { |h, k| h[k] = {count: 0, total_time_ms: 0.0, type: nil} }
      local_sql_queries.each do |q|
        sig = (q[:sql] || "UNKNOWN").to_s
        entry = query_signatures[sig]
        entry[:count] += 1
        entry[:total_time_ms] += (q[:duration_ms] || 0.0).to_f
        entry[:type] ||= q[:query_type]
      end

      # Capture post-block memory state — always, regardless of config.
      gc_after = begin; GC.stat; rescue; {}; end
      memory_after_mb = begin; DeadBro::MemoryHelpers.rss_mb; rescue; memory_before_mb; end
      object_counts_after = begin
        defined?(ObjectSpace) && ObjectSpace.respond_to?(:count_objects) ? ObjectSpace.count_objects.dup : {}
      rescue; {}; end

      memory_delta_mb = (memory_after_mb - memory_before_mb).round(2)

      # Large object scan — full ObjectSpace walk. analyze is debug-only, not hot path.
      large_objects = begin
        if defined?(ObjectSpace) && ObjectSpace.respond_to?(:each_object) && ObjectSpace.respond_to?(:memsize_of)
          found = []
          ObjectSpace.each_object do |obj|
            size = begin; ObjectSpace.memsize_of(obj); rescue; 0; end
            next unless size > 1_000_000
            klass = begin; obj.class.name || "Unknown"; rescue; "Unknown"; end
            found << {class_name: klass, size_mb: (size / 1_000_000.0).round(2)}
            break if found.length >= 50
          end
          found.sort_by { |h| -h[:size_mb] }
        else
          []
        end
      rescue; []; end

      detailed_memory_summary = DeadBro::MemoryDetails.build(
        gc_before: gc_before,
        gc_after: gc_after,
        memory_before_mb: memory_before_mb,
        memory_after_mb: memory_after_mb,
        object_counts_before: object_counts_before,
        object_counts_after: object_counts_after,
        large_objects: large_objects
      )

      # Build structured result hash to return to the caller
      sql_queries_detail = query_signatures.map do |sig, data|
        {
          sql: sig,
          query_type: data[:type] || "SQL",
          count: data[:count],
          total_time_ms: data[:total_time_ms].round(2)
        }
      end

      analysis_result = AnalysisResult.new(
        label: label,
        total_time_ms: total_time_ms,
        sql_count: sql_count,
        sql_time_ms: sql_time_ms,
        sql_queries: sql_queries_detail,
        memory_before_mb: memory_before_mb,
        memory_after_mb: memory_after_mb,
        memory_delta_mb: memory_delta_mb,
        memory_details: detailed_memory_summary,
        verbose: verbose
      )
    end

    raise error if error
    analysis_result
  end

  # Time a named block during an instrumented request or background job.
  #
  # When watch_enabled is on and tracking is active (web request or job),
  # records elapsed time, optional tags, nested SQL count/duration, and errors
  # as watch_events in the APM payload for the Request Trace waterfall.
  #
  # Nested watch blocks: each span's sql_count/sql_duration_ms is the SQL that
  # ran while that block was active. Parent spans include SQL from nested child
  # spans (inclusive). Inner spans show their own slice; do not add parent and
  # child SQL counts together.
  #
  # When disabled or outside an instrumented context, yields with no overhead
  # beyond a single config check.
  #
  # Usage:
  #   DeadBro.watch("load users") { User.where(active: true).load }
  #   DeadBro.watch("sync billing", customer_id: user.id) { sync!(user) }
  #
  # Compare to DeadBro.analyze — analyze is local-only console profiling;
  # watch spans are sent to the DeadBro dashboard when enabled.
  def self.watch(label = nil, **tags, &block)
    WatchTracker.watch(label, **tags, &block)
  end
end
