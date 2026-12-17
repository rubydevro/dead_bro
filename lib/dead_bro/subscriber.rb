# frozen_string_literal: true

require "digest"
require "uri"
require "active_support/notifications"

module DeadBro
  class Subscriber
    EVENT_NAME = "process_action.action_controller"

    def self.subscribe!(client: Client.new)
      # A request drawn as a super sample stays one when its type needs one.
      ActiveSupport::Notifications.subscribe("start_processing.action_controller", DeadBro::SuperSample::RequestListener.new)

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
          if DeadBro.configuration.excluded_controller?(controller_name, action_name)
            drain_request_tracking
            next
          end
          unless DeadBro.configuration.exclusive_controller?(controller_name, action_name)
            drain_request_tracking
            next
          end
        rescue
          drain_request_tracking
          next
        end

        has_error = data[:exception] || data[:exception_object]
        request_type_key = "#{controller_name}##{action_name}"
        # Errors always ship regardless of sampling (this is what the docs promise),
        # and so does a super sample.
        unless has_error || super_sample || DeadBro.configuration.should_sample?(request_type_key)
          drain_request_tracking
          next
        end

        duration_ms = ((finished - started) * 1000.0).round(2)

        # Time spent in Rack middleware before ActionController took over (routing, session, auth, etc.)
        rack_start = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
        rack_duration_ms = rack_start ? ([((started - rack_start) * 1000.0), 0].max).round(2) : nil

        # Stop SQL tracking and get collected queries (this was started by the request)
        sql_queries = DeadBro::SqlSubscriber.stop_request_tracking
        transaction_events = DeadBro::SqlSubscriber.last_transaction_events

        # Stop cache, redis, and elasticsearch tracking
        cache_events = defined?(DeadBro::CacheSubscriber) ? DeadBro::CacheSubscriber.stop_request_tracking : []
        redis_events = defined?(DeadBro::RedisSubscriber) ? DeadBro::RedisSubscriber.stop_request_tracking : []
        elasticsearch_events = defined?(DeadBro::ElasticsearchSubscriber) ? DeadBro::ElasticsearchSubscriber.stop_request_tracking : []

        # Stop DB connection pool wait tracking
        db_connection_stats = defined?(DeadBro::DbConnectionSubscriber) ? DeadBro::DbConnectionSubscriber.stop_request_tracking : {}

        # Stop GC pressure tracking — diff minor/major runs, objects allocated, GC time
        gc_pressure = defined?(DeadBro::GcTracker) ? DeadBro::GcTracker.stop_request_tracking : {}

        # Stop AR object instantiation tracking
        ar_instantiation_count = defined?(DeadBro::ArObjectTracker) ? DeadBro::ArObjectTracker.stop_request_tracking : nil

        # Stop CPU time tracking — thread CPU time consumed by this request
        cpu_time_ms = defined?(DeadBro::CpuTracker) ? DeadBro::CpuTracker.stop_request_tracking : nil

        # Stop view rendering tracking and get collected view events
        view_events = DeadBro::ViewRenderingSubscriber.stop_request_tracking
        view_performance = DeadBro::ViewRenderingSubscriber.analyze_view_performance(view_events)

        watch_events = defined?(DeadBro::WatchTracker) ? DeadBro::WatchTracker.stop_request_tracking : []

        # Per-phase allocation attribution (under memory tracking) — which phase
        # allocated the request's objects (sql / view / elasticsearch).
        allocation_phases = if DeadBro.configuration.memory_tracking_enabled && defined?(DeadBro::MemoryPhaseTracker)
          DeadBro::MemoryPhaseTracker.stop_request_tracking
        else
          {}
        end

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

        # One GC.stat read for both the leak-detection sample and the payload.
        end_gc_stats = gc_stats

        request_id = safe_request_id(data)

        # Record memory sample for leak detection (only if memory tracking enabled)
        if DeadBro.configuration.memory_tracking_enabled
          DeadBro::MemoryLeakDetector.record_memory_sample({
            memory_usage: memory_usage_mb,
            gc_count: end_gc_stats[:count],
            heap_pages: end_gc_stats[:heap_allocated_pages],
            object_count: end_gc_stats[:heap_live_slots],
            request_id: request_id,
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
          memory_usage: memory_usage_mb,
          gc_stats: end_gc_stats,
          sql_count: sql_count(sql_queries),
          sql_cached_count: sql_cached_count(sql_queries),
          sql_queries: sql_queries,
          transaction_events: transaction_events,
          http_outgoing: Thread.current[:dead_bro_http_events] || [],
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
          queue_duration_ms: Thread.current[:dead_bro_queue_duration_ms],
          db_connection_wait_ms: db_connection_stats[:wait_ms],
          db_connection_checkouts: db_connection_stats[:checkouts],
          gc_pressure: gc_pressure,
          ar_instantiation_count: ar_instantiation_count,
          cpu_time_ms: cpu_time_ms,
          watch_events: watch_events,
          logs: DeadBro.logger.logs
        }
        detail_fields[:super_sample] = true if super_sample
        # The span tree (see SpanTracker); the middleware spans are added when
        # the payload is sent.
        spans = DeadBro::SpanTracker.payload_spans
        if spans
          detail_fields[:spans] = spans
          spans_dropped = DeadBro::SpanTracker.payload_spans_dropped
          detail_fields[:spans_dropped] = spans_dropped if spans_dropped
        end

        # Report exceptions attached to this action (e.g. controller/view errors)
        if data[:exception] || data[:exception_object]
          begin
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
              path: safe_path(data),
              status: data[:status],
              duration_ms: duration_ms,
              rails_env: DeadBro.env,
              host: DeadBro.safe_hostname,
              request_host: safe_request_host(data),
              request_id: request_id,
              process_kind: DeadBro.process_kind,
              params: safe_params(data),
              user_agent: safe_user_agent(data),
              user_id: extract_user_id(data),
              exception_class: exception_class || exception_obj&.class&.name,
              message: sanitize_string(message),
              backtrace: backtrace,
              fingerprint: compute_error_fingerprint(exception_obj),
              cause_chain: build_cause_chain(exception_obj),
              error: true
            )

            event_name = (exception_class || exception_obj&.class&.name || "exception").to_s
            DeadBro::SpanTracker.post(client, event_name, error_payload, request_type_key)
          rescue
          ensure
            next
          end
        end

        payload = detail_fields.merge(
          controller: data[:controller],
          action: data[:action],
          format: data[:format],
          method: data[:method],
          path: safe_path(data),
          status: data[:status],
          started_at: started.utc.iso8601(3),
          duration_ms: duration_ms,
          host: DeadBro.safe_hostname,
          request_host: safe_request_host(data),
          request_id: request_id,
          rails_env: DeadBro.env,
          process_kind: DeadBro.process_kind,
          params: safe_params(data),
          user_agent: safe_user_agent(data),
          user_id: extract_user_id(data)
        )
        # Sent with force: true — the sampling decision (global or
        # per-request-type) was already made above; client#post_metric must not
        # re-roll it with the global-only rate, which would silently override a
        # per-type sample rate. Held until the middleware chain returns when the
        # request runs inside one (see SpanTracker.post).
        DeadBro::SpanTracker.post(client, name, payload, request_type_key)
      rescue *DeadBro::CONTAINED_ERRORS
        # Anything raised here would fail the host's request (see
        # DeadBro::CONTAINED_ERRORS) — drop this request's metrics instead.
        drain_request_tracking
      ensure
        DeadBro::SuperSample.finish_request
      end
    end

    # Release per-subscriber thread-local state when we've decided not to build
    # a payload (disabled / excluded / sampled out). Without this, a subsequent
    # request reusing the same Puma thread would see stale queries/events.
    def self.drain_request_tracking
      # wait_for_explains: false — the result is discarded, so don't block this
      # thread waiting on pending EXPLAIN plans.
      # stop_request_tracking also pops the transaction-events stack (see its comment).
      DeadBro::SqlSubscriber.stop_request_tracking(wait_for_explains: false) if defined?(DeadBro::SqlSubscriber)
      DeadBro::CacheSubscriber.stop_request_tracking if defined?(DeadBro::CacheSubscriber)
      DeadBro::RedisSubscriber.stop_request_tracking if defined?(DeadBro::RedisSubscriber)
      DeadBro::ElasticsearchSubscriber.stop_request_tracking if defined?(DeadBro::ElasticsearchSubscriber)
      DeadBro::ViewRenderingSubscriber.stop_request_tracking if defined?(DeadBro::ViewRenderingSubscriber)
      DeadBro::LightweightMemoryTracker.stop_request_tracking if defined?(DeadBro::LightweightMemoryTracker)
      DeadBro::MemoryPhaseTracker.stop_request_tracking if defined?(DeadBro::MemoryPhaseTracker)
      if Thread.current[:dead_bro_alloc_active]
        DeadBro::MemoryTrackingSubscriber.stop_request_tracking if defined?(DeadBro::MemoryTrackingSubscriber)
        DeadBro::AllocationSourceSampler.stop if defined?(DeadBro::AllocationSourceSampler)
      end
      Thread.current[:dead_bro_alloc_active] = nil
      Thread.current[:dead_bro_http_events] = nil
      DeadBro::DbConnectionSubscriber.stop_request_tracking if defined?(DeadBro::DbConnectionSubscriber)
      DeadBro::GcTracker.stop_request_tracking if defined?(DeadBro::GcTracker)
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
    def self.safe_request_host(data)
      raw =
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

    def self.extract_user_id(data)
      data[:headers].env["warden"].user.id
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
