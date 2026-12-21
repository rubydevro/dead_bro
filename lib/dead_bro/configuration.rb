# frozen_string_literal: true

module DeadBro
  class Configuration
    # Local-only settings (not overwritten by API `settings` payloads).
    # Note: `enabled` may still be updated remotely via apply_remote_settings when the backend
    # returns it in a response; local configure() values apply until the next remote update.
    attr_accessor :api_key, :open_timeout, :read_timeout, :enabled, :ruby_dev,
      :circuit_breaker_enabled, :circuit_breaker_failure_threshold, :circuit_breaker_recovery_timeout,
      :circuit_breaker_retry_timeout, :disk_paths, :interfaces_ignore

    # Local-only opt-in for EXPLAIN plan capture on slow queries. The gem runs
    # DB statements (plan-only EXPLAIN) when this is on, so it must be enabled
    # in the app's own config — remote settings can only turn it OFF, never on
    # (see apply_remote_settings). Effective state: #explain_active?
    attr_accessor :explain_enabled

    # Compatibility for initializers written before the EXPLAIN option was renamed.
    alias_method :explain_analyze_enabled, :explain_enabled
    alias_method :explain_analyze_enabled=, :explain_enabled=

    # Middleware spans. false in the app's initializer leaves the middleware
    # stack as Rails builds it, without a MiddlewareProbe around each
    # middleware and the router, so the span tree starts at the controller
    # action; it's read when Rails builds the stack, after the initializers.
    # With the probes in place, the dashboard's setting of the same name turns
    # their recording on and off (see #middleware_spans_active?).
    attr_accessor :middleware_spans_enabled

    # ViewComponent renders. On by default: if the app uses ViewComponent and
    # hasn't turned on its instrumentation, DeadBro turns it on at boot so
    # components show up in view timing and the span tree. false leaves
    # ViewComponent as it is (components are still timed if the app sets
    # config.view_component.instrumentation_enabled itself). Local-only.
    attr_accessor :view_components_enabled

    # Remote-managed settings (overwritten by backend JSON `settings` on successful API responses)
    attr_accessor :memory_tracking_enabled, :allocation_tracking_enabled, :allocation_sample_rate,
      :sample_rate, :slow_query_threshold_ms, :watch_enabled,
      :monitor_enabled, :enable_db_stats, :enable_process_stats, :enable_system_stats,
      :max_sql_queries_to_send, :max_logs_to_send, :report_routing_errors,
      :rails_logs_enabled

    # Readers for exclusion lists. Writers are defined below so we can compile
    # and cache the regex form once, instead of rebuilding it per request.
    attr_reader :excluded_controllers, :excluded_jobs, :exclusive_controllers, :exclusive_jobs

    # Per-request-type sample rate overrides, keyed by exact "Controller#action"
    # (or "JobClass#perform") strings — same identity ApmRequestType uses server-side.
    attr_reader :sample_rates_by_type

    # How many super samples each request type still needs, keyed like
    # sample_rates_by_type (see DeadBro::SuperSample). Every settings response
    # replaces it with the numbers the backend still needs.
    attr_reader :super_samples_by_type

    # Tracks when we last received settings from the backend (in-memory only)
    attr_accessor :settings_received_at

    # After HTTP 507 Insufficient Storage from the API, skip all tracking until this
    # UTC time (in-memory only). Cleared on the next successful API response.
    attr_accessor :skip_until

    # Last successful heartbeat HTTP response time while disabled (in-memory only)
    attr_accessor :last_heartbeat_at

    # Throttles heartbeat attempts to HEARTBEAT_INTERVAL (set when a heartbeat request is started)
    attr_accessor :last_heartbeat_attempt_at

    HEARTBEAT_INTERVAL = 60 # seconds

    METRICS_BACKEND_SKIP_AFTER_507_SECONDS = 600 # 10 minutes

    # First non-empty ENV value wins for release/revision payloads and deploy grouping on the server.
    # Order is roughly: DeadBro-native → common CI/hosting → observability tooling.
    DEPLOY_REVISION_ENV_KEYS = %w[
      DEAD_BRO_DEPLOY_ID
      dead_bro_DEPLOY_ID
      GIT_REV
      GIT_COMMIT
      GIT_COMMIT_SHA
      GIT_SHA
      CODEBUILD_RESOLVED_SOURCE_REVISION
      HEROKU_SLUG_COMMIT
      RENDER_GIT_COMMIT
      DD_VERSION
      APP_REVISION
      RELEASE_VERSION
      SOURCE_VERSION
    ].freeze

    REMOTE_SETTING_KEYS = %w[
      enabled sample_rate memory_tracking_enabled allocation_tracking_enabled allocation_sample_rate
      explain_enabled slow_query_threshold_ms max_sql_queries_to_send max_logs_to_send
      watch_enabled excluded_controllers excluded_jobs exclusive_controllers exclusive_jobs
      monitor_enabled enable_db_stats enable_process_stats enable_system_stats
      sample_rates_by_type report_routing_errors middleware_spans_enabled
      super_samples_by_type rails_logs_enabled
    ].freeze

    def initialize
      @api_key = nil
      @open_timeout = 1.0
      @read_timeout = 1.0
      @enabled = true
      @ruby_dev = false
      @circuit_breaker_enabled = true
      @circuit_breaker_failure_threshold = 3
      @circuit_breaker_recovery_timeout = 60
      @circuit_breaker_retry_timeout = 300
      @explicit_deploy_revision = nil
      @disk_paths = ["/"]
      @interfaces_ignore = %w[lo lo0 docker0]
      @middleware_spans_enabled = true
      @view_components_enabled = true
      # The dashboard's switch for recording middleware spans; on until a
      # settings response says otherwise (older backends never send it).
      @remote_middleware_spans_enabled = true

      # Remote-managed defaults (used until backend sends real values)
      @sample_rate = 100
      @memory_tracking_enabled = true
      @allocation_tracking_enabled = false
      # When allocation tracking is on, the heavy per-request work (object-space
      # sampling, allocation-source tracing) runs on this % of requests so the
      # ~2-5ms overhead can be capped without turning the feature fully off.
      @allocation_sample_rate = 100
      @explain_enabled = false
      # Remote kill switch for EXPLAIN capture. Defaults to true so a local
      # opt-in works against older backends that never send the key; any
      # response that sends explain_enabled: false turns capture off.
      @remote_explain_enabled = true
      @slow_query_threshold_ms = 500
      @max_sql_queries_to_send = 500
      @max_logs_to_send = 100
      @watch_enabled = false
      self.excluded_controllers = []
      self.excluded_jobs = []
      self.exclusive_controllers = []
      self.exclusive_jobs = []
      self.sample_rates_by_type = {}
      self.super_samples_by_type = {}
      @monitor_enabled = false
      @enable_db_stats = false
      @enable_process_stats = false
      @enable_system_stats = false
      # A request that matches no route raises ActionController::RoutingError in
      # the middleware stack, not in a controller. ErrorMiddleware sends those
      # only when this is on.
      @report_routing_errors = false
      # The lines the app writes through Rails.logger during a request or job
      # are sent with its sample only when this is on (see DeadBro::RailsLogs).
      @rails_logs_enabled = false

      @settings_received_at = nil
      @skip_until = nil
      @last_heartbeat_at = nil
      @last_heartbeat_attempt_at = nil
      @settings_mutex = Mutex.new
    end

    # Current release revision sent as `revision` on all API payloads — same semantics as `#resolve_deploy_id`.
    def deploy_id
      resolve_deploy_id
    end

    # Overrides ENV-based resolution when set to a non-empty string (or clears override when nil/blank).
    def deploy_id=(value)
      s = value&.respond_to?(:to_s) ? value.to_s.strip : ""
      @explicit_deploy_revision = s.empty? ? nil : s
    end

    def excluded_controllers=(value)
      @excluded_controllers = Array(value).map(&:to_s)
      @compiled_excluded_controllers = compile_patterns(@excluded_controllers)
    end

    def excluded_jobs=(value)
      @excluded_jobs = Array(value).map(&:to_s)
      @compiled_excluded_jobs = compile_patterns(@excluded_jobs)
    end

    def exclusive_controllers=(value)
      @exclusive_controllers = Array(value).map(&:to_s)
      @compiled_exclusive_controllers = compile_patterns(@exclusive_controllers)
    end

    def exclusive_jobs=(value)
      @exclusive_jobs = Array(value).map(&:to_s)
      @compiled_exclusive_jobs = compile_patterns(@exclusive_jobs)
    end

    # Exact-match only — no wildcard/regex support, unlike the exclusion lists.
    def sample_rates_by_type=(value)
      return @sample_rates_by_type = {} unless value.is_a?(Hash)

      @sample_rates_by_type = value.each_with_object({}) do |(k, v), memo|
        memo[k.to_s] = v.to_i
      end
    end

    def super_samples_by_type=(value)
      return @super_samples_by_type = {} unless value.is_a?(Hash)

      @super_samples_by_type = value.each_with_object({}) do |(k, v), memo|
        memo[k.to_s] = v.to_i
      end
    end

    # Apply a settings hash received from the backend response.
    # Only known keys are applied; unknown keys are silently ignored.
    # Serialized so concurrent HTTP threads do not interleave writes with request-thread reads.
    def apply_remote_settings(hash)
      return unless hash.is_a?(Hash)

      # Accept older servers; the canonical key wins when both are present.
      hash = hash.transform_keys(&:to_s)
      if hash.key?("explain_analyze_enabled") && !hash.key?("explain_enabled")
        hash["explain_enabled"] = hash["explain_analyze_enabled"]
      end

      @settings_mutex.synchronize do
        hash.each do |key, value|
          k = key.to_s
          next unless REMOTE_SETTING_KEYS.include?(k)

          case k
          when "sample_rate", "allocation_sample_rate", "slow_query_threshold_ms", "max_sql_queries_to_send", "max_logs_to_send"
            send(:"#{k}=", value.to_i)
          when "explain_enabled"
            # EXPLAIN runs statements against the customer DB, so the backend
            # must never be able to switch it on — only off. The local opt-in
            # (explain_enabled) stays untouched; see #explain_active?
            @remote_explain_enabled = !!value
          when "middleware_spans_enabled"
            # The probes are already in place (or not) by now; this only turns
            # their recording on and off. The local value stays as it was.
            @remote_middleware_spans_enabled = !!value
          when "enabled", "memory_tracking_enabled", "allocation_tracking_enabled", "watch_enabled",
               "monitor_enabled", "enable_db_stats", "enable_process_stats", "enable_system_stats",
               "report_routing_errors", "rails_logs_enabled"
            send(:"#{k}=", !!value)
          when "excluded_controllers", "excluded_jobs", "exclusive_controllers", "exclusive_jobs"
            send(:"#{k}=", Array(value).map(&:to_s))
          when "sample_rates_by_type", "super_samples_by_type"
            send(:"#{k}=", value)
          end
        end
      end
    end

    # EXPLAIN capture requires BOTH the local opt-in and the remote flag —
    # locally off means off no matter what the backend sends.
    def explain_active?
      !!(@explain_enabled && @remote_explain_enabled)
    end

    # Middleware spans are recorded when the app hasn't turned them off in its
    # initializer (which also leaves the stack without probes) and the
    # dashboard hasn't either.
    def middleware_spans_active?
      !!(@middleware_spans_enabled && @remote_middleware_spans_enabled)
    end

    alias_method :explain_analyze_active?, :explain_active?

    def heartbeat_due?
      return false if api_key.nil?
      last_heartbeat_attempt_at.nil? || (Time.now.utc - last_heartbeat_attempt_at) >= HEARTBEAT_INTERVAL
    end

    def skip_tracking?
      t = skip_until
      return false unless t

      Time.now.utc < t
    end

    # Whether a request or job could be sent at all. Client#post_metric drops
    # every metric, forced ones (errors, super samples) included, while the gem
    # is disabled (as when tracking is turned off for the app in the dashboard)
    # or backing off (skip_until). The middleware and the job start hook ask
    # this before they start any tracking, so a request or job that can't be
    # sent records no SQL, memory or GC data and builds no payload.
    def tracking_enabled?
      !!enabled && !skip_tracking?
    end

    def watch_enabled?
      !!@watch_enabled
    end

    def resolve_deploy_id
      explicit = @explicit_deploy_revision&.to_s&.strip
      return explicit unless explicit.nil? || explicit.empty?

      DEPLOY_REVISION_ENV_KEYS.each do |key|
        v = ENV[key]
        next unless v.respond_to?(:to_s)

        stripped = v.to_s.strip
        next if stripped.empty?

        return stripped
      end

      revision = read_revision_file
      return revision unless revision.nil? || revision.empty?

      DeadBro.process_deploy_id
    end

    # Controllers DeadBro never tracks, whatever the exclusion list says. The list is
    # remote-managed and replaced wholesale whenever settings arrive, so a default put
    # in it would be wiped on the first response; this is checked ahead of it instead.
    #
    # BroHub (the bro_hub gem) is an admin dashboard mounted in the app. Its pages are not the
    # app's own traffic, and its DeadBro section fetches from DeadBro, so tracking it would feed
    # DeadBro's own reads back in. DeadBroHub is the same section from the older dead_bro_hub gem.
    BUILT_IN_EXCLUDED_CONTROLLER_PREFIXES = ["BroHub::", "DeadBroHub::"].freeze

    def excluded_controller?(controller_name, action_name = nil)
      name = controller_name.to_s
      return true if BUILT_IN_EXCLUDED_CONTROLLER_PREFIXES.any? { |prefix| name.start_with?(prefix) }

      compiled = @compiled_excluded_controllers
      return false if compiled.nil? || compiled.empty?

      if action_name
        target = "#{controller_name}##{action_name}"
        compiled.each do |entry|
          if entry[:has_hash]
            return true if match_compiled?(target, entry)
          elsif match_compiled?(controller_name, entry)
            return true
          end
        end
        return false
      end

      compiled.each do |entry|
        next if entry[:has_hash]
        return true if match_compiled?(controller_name, entry)
      end
      false
    end

    def excluded_job?(job_class_name)
      compiled = @compiled_excluded_jobs
      return false if compiled.nil? || compiled.empty?
      compiled.any? { |entry| match_compiled?(job_class_name, entry) }
    end

    def exclusive_job?(job_class_name)
      compiled = @compiled_exclusive_jobs
      return true if compiled.nil? || compiled.empty?
      compiled.any? { |entry| match_compiled?(job_class_name, entry) }
    end

    def exclusive_controller?(controller_name, action_name)
      compiled = @compiled_exclusive_controllers
      return true if compiled.nil? || compiled.empty?
      target = "#{controller_name}##{action_name}"
      compiled.any? { |entry| match_compiled?(target, entry) }
    end

    def should_sample?(request_type_key = nil)
      sample_rate = if request_type_key && @sample_rates_by_type.key?(request_type_key.to_s)
        @sample_rates_by_type[request_type_key.to_s]
      else
        resolve_sample_rate
      end
      sample_rate = 100 if sample_rate.nil?

      return true if sample_rate >= 100
      return false if sample_rate <= 0

      # Generate random number 1-100 and check if it's within sample rate
      rand(1..100) <= sample_rate
    end

    # Per-request decision: should this request pay for the heavy allocation
    # tracking (object-space sampling + allocation-source tracing)? Combines the
    # on/off flag with allocation_sample_rate. Decide once at request start and
    # reuse the cached result for the matching stop, so start/stop agree.
    def allocation_tracking_active?
      return false unless allocation_tracking_enabled

      rate = allocation_sample_rate.to_i
      return true if rate >= 100
      return false if rate <= 0

      rand(1..100) <= rate
    end

    # Returns the configured sample_rate only (no ENV fallback). Use DeadBro.configure or remote settings.
    def resolve_sample_rate
      @sample_rate
    end

    def resolve_api_key
      return @api_key unless @api_key.nil?

      ENV["DEAD_BRO_API_KEY"]
    end

    private

    # Capistrano (and similar) write the deployed git SHA to REVISION in the app root.
    def read_revision_file
      return nil unless defined?(Rails) && Rails.respond_to?(:root)

      path = Rails.root.join("REVISION")
      return nil unless path.file?

      stripped = File.read(path).strip
      stripped.empty? ? nil : stripped
    rescue
      nil
    end

    # Turn a list of user-facing patterns into {pattern, has_hash, regex}
    # entries. Regex is nil when the pattern is a plain literal (cheaper eq
    # compare). Compiling up-front removes per-request regex allocation.
    def compile_patterns(patterns)
      Array(patterns).map do |pat|
        s = pat.to_s
        has_hash = s.include?("#")
        regex = if s.include?("*")
          if has_hash
            Regexp.new("\\A" + Regexp.escape(s).gsub("\\*", ".*") + "\\z")
          else
            Regexp.new("\\A" + Regexp.escape(s).gsub("\\*", "[^:]*") + "\\z")
          end
        end
        {pattern: s, has_hash: has_hash, regex: regex}
      end
    rescue
      []
    end

    def match_compiled?(name, entry)
      return false if name.nil? || entry.nil?
      n = name.to_s
      if entry[:regex]
        !!(n =~ entry[:regex])
      else
        n == entry[:pattern]
      end
    rescue
      false
    end
  end
end
