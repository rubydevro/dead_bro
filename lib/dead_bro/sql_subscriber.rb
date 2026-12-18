# frozen_string_literal: true

begin
  require "active_support/notifications"
rescue LoadError
  # ActiveSupport not available
end

module DeadBro
  class SqlSubscriber
    SQL_EVENT_NAME = "sql.active_record"
    THREAD_LOCAL_KEY = :dead_bro_sql_queries
    THREAD_LOCAL_ALLOC_START_KEY = :dead_bro_sql_alloc_start
    THREAD_LOCAL_ALLOC_RESULTS_KEY = :dead_bro_sql_alloc_results
    THREAD_LOCAL_BACKTRACE_KEY = :dead_bro_sql_backtraces
    THREAD_LOCAL_EXPLAIN_PENDING_KEY = :dead_bro_explain_pending
    THREAD_LOCAL_CALL_COUNTS_KEY     = :dead_bro_sql_call_counts
    THREAD_LOCAL_AGGREGATES_KEY      = :dead_bro_sql_aggregates
    THREAD_LOCAL_TXN_EVENTS_KEY      = :dead_bro_sql_txn_events
    MAX_TRACKED_QUERIES = 1000
    # Transaction control breadcrumbs (BEGIN/COMMIT/ROLLBACK/...) are cheap and rare
    # compared to queries, but a pathological retry loop could still spam them.
    MAX_TRACKED_TXN_EVENTS = 200
    # A tracking context's frames until its first query or transaction event,
    # so a request that runs no SQL allocates nothing for them.
    NO_QUERIES = [].freeze
    NO_AGGREGATES = {}.freeze
    NO_TXN_EVENTS = [].freeze

    # Number of identical queries within one request that triggers N+1 detection.
    N_PLUS_ONE_THRESHOLD = 5

    NORMALIZE_PARAM_RE   = /\$\d+/.freeze
    NORMALIZE_NUMERIC_RE = /\b\d+(\.\d+)?\b/.freeze
    NORMALIZE_IN_RE      = /\bIN\s*\([^)]+\)/i.freeze
    NORMALIZE_SPACE_RE   = /\s+/.freeze

    # The length a statement is cut to before it is sent (see sanitize_sql).
    SANITIZE_MAX_LENGTH = 1000

    # Rails' own adapters (MySQL, PostgreSQL, SQLite3, at least 7.1 through 8.1 —
    # the versions checked directly in this repo) log every transaction-control
    # statement under the single generic name "TRANSACTION"
    # (`internal_execute("BEGIN", "TRANSACTION", ...)`, `internal_execute("COMMIT",
    # "TRANSACTION", ...)`, etc. — see AbstractMysqlAdapter/PostgreSQL::DatabaseStatements/
    # SQLite3::DatabaseStatements). "BEGIN"/"COMMIT"/"ROLLBACK"/"SAVEPOINT"/"RELEASE"
    # as literal `name` values are kept here only as a defensive fallback for
    # adapters/older Rails versions that might still emit them directly — the actual
    # operation for a "TRANSACTION"-named event is derived from the SQL text itself
    # (see transaction_operation_for below), since the name alone can't distinguish
    # BEGIN from COMMIT from a SAVEPOINT.
    TXN_CONTROL_NAMES = %w[BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE TRANSACTION].freeze

    TXN_OPERATION_FROM_SQL = [
      [/\A\s*ROLLBACK\s+TO\s+SAVEPOINT/i, "ROLLBACK TO SAVEPOINT"],
      [/\A\s*RELEASE\s+SAVEPOINT/i, "RELEASE SAVEPOINT"],
      [/\A\s*SAVEPOINT/i, "SAVEPOINT"],
      [/\A\s*BEGIN/i, "BEGIN"],
      [/\A\s*COMMIT/i, "COMMIT"],
      [/\A\s*ROLLBACK/i, "ROLLBACK"]
    ].freeze

    # data[:name] is only ever "TRANSACTION" in current Rails — this derives the
    # actual verb (BEGIN/COMMIT/ROLLBACK/SAVEPOINT/RELEASE SAVEPOINT/ROLLBACK TO
    # SAVEPOINT) from the SQL text so breadcrumbs are still meaningful. A literal
    # non-"TRANSACTION" name (older Rails/adapter) is passed through unchanged.
    def self.transaction_operation_for(name, sql)
      return name unless name == "TRANSACTION"
      sql_str = sql.to_s
      TXN_OPERATION_FROM_SQL.each do |re, op|
        return op if sql_str.match?(re)
      end
      name
    rescue
      name
    end

    # True when there is at least one active tracking context (e.g. for nested jobs).
    def self.tracking_active?
      stack = Thread.current[THREAD_LOCAL_KEY]
      stack.is_a?(Array) && stack.any?
    end

    # Current queries array (top of stack); nil if no active tracking.
    def self.current_queries_array
      stack = Thread.current[THREAD_LOCAL_KEY]
      return nil unless stack.is_a?(Array) && stack.any?
      stack.last
    end

    # Current transaction-events array (top of stack, created by the first
    # event); nil if no active tracking.
    def self.current_txn_events_array
      stack = Thread.current[THREAD_LOCAL_TXN_EVENTS_KEY]
      return nil unless stack.is_a?(Array) && !stack.empty?
      stack[-1] ||= []
    end

    # Sum of SQL counts and durations recorded so far in the active tracking
    # context. Used by WatchTracker to attribute SQL to a DeadBro.watch block.
    def self.current_sql_metrics
      agg_stack = Thread.current[THREAD_LOCAL_AGGREGATES_KEY]
      aggregates_h = (agg_stack.is_a?(Array) && agg_stack.any?) ? agg_stack.last : {}
      return {count: 0, duration_ms: 0.0} unless aggregates_h.is_a?(Hash) && aggregates_h.any?

      {
        count: aggregates_h.values.sum { |a| (a[:count] || 0).to_i },
        duration_ms: aggregates_h.values.sum { |a| (a[:total_duration_ms] || 0.0).to_f }.round(2)
      }
    rescue StandardError
      {count: 0, duration_ms: 0.0}
    end

    # Check if we should continue tracking based on count and time limits
    def self.should_continue_tracking?(current_queries_array, max_count)
      return false unless current_queries_array.is_a?(Array)

      # Check count limit
      return false if current_queries_array.length >= DeadBro::SuperSample.limit(max_count)

      # Check time limit
      start_time = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
      if start_time
        elapsed_seconds = Time.now - start_time
        return false if elapsed_seconds >= DeadBro::MAX_TRACKING_DURATION_SECONDS
      end

      true
    end

    def self.normalize_for_n_plus_one(sql)
      return "" unless sql.is_a?(String)
      s = sql.dup
      s.gsub!(NORMALIZE_PARAM_RE, "?")
      s.gsub!(NORMALIZE_NUMERIC_RE, "?")
      s.gsub!(NORMALIZE_IN_RE, "IN (?)")
      s.gsub!(NORMALIZE_SPACE_RE, " ")
      s.strip!
      s.downcase!
      s
    rescue
      sql.to_s.downcase
    end

    # Records a lightweight breadcrumb for a transaction-control statement
    # (BEGIN/COMMIT/ROLLBACK/SAVEPOINT/RELEASE) — enough to show, e.g., that the
    # queries preceding an error ran inside a transaction that was rolled back,
    # without the cost of treating it like a tracked query (no backtrace/EXPLAIN).
    def self.record_transaction_event(name, started, finished)
      current = current_txn_events_array
      return unless current
      return if current.length >= DeadBro::SuperSample.limit(MAX_TRACKED_TXN_EVENTS)

      tracking_start = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
      start_offset_ms = tracking_start ? ((started - tracking_start) * 1000.0).round(2) : nil

      event = {
        event: name,
        duration_ms: ((finished - started) * 1000.0).round(2),
        start_offset_ms: start_offset_ms
      }
      parent_id = DeadBro::SpanTracker.current_id
      event[:parent_id] = parent_id if parent_id
      current << event
    rescue
      nil
    end

    def self.subscribe!
      # Subscribe with a start/finish listener to measure allocations per query
      if ActiveSupport::Notifications.notifier.respond_to?(:subscribe)
        begin
          ActiveSupport::Notifications.notifier.subscribe(SQL_EVENT_NAME, SqlAllocListener.new)
        rescue
        end
      end

      ActiveSupport::Notifications.subscribe(SQL_EVENT_NAME) do |name, started, finished, _unique_id, data|
        next if data[:name] == "SCHEMA" || data[:name] == "CACHE"

        if TXN_CONTROL_NAMES.include?(data[:name])
          record_transaction_event(transaction_operation_for(data[:name], data[:sql]), started, finished)
          next
        end

        # Only track queries that are part of the current request (top of stack for nested jobs)
        current = current_queries_array
        next unless current
        unique_id = _unique_id
        allocations = nil
        begin
          alloc_results = Thread.current[THREAD_LOCAL_ALLOC_RESULTS_KEY]
          allocations = alloc_results && alloc_results.delete(unique_id)
        rescue
        end

        duration_ms = ((finished - started) * 1000.0).round(2)
        original_sql = data[:sql]

        tracking_start = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
        start_offset_ms = tracking_start ? ((started - tracking_start) * 1000.0).round(2) : nil

        threshold = begin
          DeadBro.configuration.slow_query_threshold_ms
        rescue
          500
        end
        sanitized_sql  = sanitize_sql(original_sql, data[:connection])
        captured_trace = (duration_ms >= threshold.to_f) ? capture_app_backtrace : []

        cc_stack     = Thread.current[THREAD_LOCAL_CALL_COUNTS_KEY]
        agg_stack    = Thread.current[THREAD_LOCAL_AGGREGATES_KEY]
        # Both are created by the context's first query (see start_request_tracking).
        call_counts  = (cc_stack[-1] ||= {}) if cc_stack.is_a?(Array) && !cc_stack.empty?
        aggregates_h = (agg_stack[-1] ||= {}) if agg_stack.is_a?(Array) && !agg_stack.empty?
        normalized_key = nil

        if call_counts && aggregates_h
          normalized_key = normalize_for_n_plus_one(sanitized_sql)
          call_counts[normalized_key] = (call_counts[normalized_key] || 0) + 1
          # Capture backtrace exactly at the N+1 boundary — the stack is still meaningful here.
          if call_counts[normalized_key] == N_PLUS_ONE_THRESHOLD && captured_trace.empty?
            captured_trace = capture_app_backtrace
          end
        end

        query_info = {
          sql: sanitized_sql,
          name: data[:name],
          duration_ms: duration_ms,
          start_offset_ms: start_offset_ms,
          cached: data[:cached] || false,
          connection_id: data[:connection_id],
          trace: captured_trace,
          allocations: allocations
        }

        if should_explain_query?(duration_ms, original_sql)
          query_info[:explain_plan] = nil
          binds = data[:type_casted_binds] || data[:binds]
          start_explain_background(original_sql, data[:connection_id], query_info, binds)
        end

        if aggregates_h && normalized_key
          call_count = call_counts[normalized_key]
          if (agg = aggregates_h[normalized_key])
            agg[:count]             += 1
            agg[:total_duration_ms]  = (agg[:total_duration_ms] + duration_ms).round(2)
            agg[:max_duration_ms]    = [agg[:max_duration_ms], duration_ms].max
            agg[:min_duration_ms]    = [agg[:min_duration_ms], duration_ms].min
            agg[:total_allocations] += (allocations || 0)
            agg[:cached_count]      += 1 if query_info[:cached]
            agg[:n_plus_one]         = true if call_count >= N_PLUS_ONE_THRESHOLD
            agg[:backtrace]          = captured_trace if agg[:backtrace].empty? && !captured_trace.empty?
          else
            agg = aggregates_h[normalized_key] = {
              # What the request's span tree refers to this query by (ref).
              id:                aggregates_h.size + 1,
              sql:               sanitized_sql,
              name:              data[:name],
              count:             1,
              total_duration_ms: duration_ms,
              max_duration_ms:   duration_ms,
              min_duration_ms:   duration_ms,
              total_allocations: allocations || 0,
              cached_count:      (data[:cached] ? 1 : 0),
              n_plus_one:        false,
              start_offset_ms:   start_offset_ms,
              backtrace:         captured_trace,
              explain_plan:      nil
            }
          end
          DeadBro::SpanTracker.sql(normalized_key, agg[:id], started, finished, agg_stack.length)
        end

        if should_continue_tracking?(current, MAX_TRACKED_QUERIES)
          current = Thread.current[THREAD_LOCAL_KEY][-1] = [] if current.frozen?
          current << query_info
        end
      rescue *DeadBro::CONTAINED_ERRORS
      end
    end

    def self.start_request_tracking
      # Stack allows nested job tracking (e.g. one job performing others in the same thread).
      # This context's frames are placeholders until its first query or
      # transaction event; the maps are created by the first query, and the
      # stacks stay on the thread between requests.
      (Thread.current[THREAD_LOCAL_KEY] ||= []) << NO_QUERIES
      Thread.current[THREAD_LOCAL_ALLOC_START_KEY] = nil
      Thread.current[THREAD_LOCAL_ALLOC_RESULTS_KEY] = nil
      Thread.current[THREAD_LOCAL_BACKTRACE_KEY] = nil
      Thread.current[THREAD_LOCAL_EXPLAIN_PENDING_KEY] = nil
      (Thread.current[THREAD_LOCAL_CALL_COUNTS_KEY] ||= []) << nil
      (Thread.current[THREAD_LOCAL_AGGREGATES_KEY]  ||= []) << nil
      (Thread.current[THREAD_LOCAL_TXN_EVENTS_KEY]  ||= []) << nil
    end

    # The aggregates (one per normalized statement), slowest total first: the
    # payload's sql_queries. Takes what stop_request_tracking(sorted: false)
    # returns.
    def self.sort_aggregates(aggregates)
      values = aggregates.is_a?(Hash) ? aggregates.values : Array(aggregates)
      values.sort_by { |a| -a[:total_duration_ms] }
    end

    # wait_for_explains: false on drain paths (excluded / sampled-out requests)
    # where the result is discarded — no reason to block on pending plans.
    # sorted: false returns the aggregates Hash as is, for a caller that sorts
    # them later off the request thread (see sort_aggregates).
    def self.stop_request_tracking(wait_for_explains: true, sorted: true)
      wait_for_pending_explains(EXPLAIN_WAIT_TIMEOUT_SECONDS) if wait_for_explains

      stack = Thread.current[THREAD_LOCAL_KEY]
      raw_queries = (stack.is_a?(Array) && !stack.empty?) ? stack.pop : NO_QUERIES

      agg_stack    = Thread.current[THREAD_LOCAL_AGGREGATES_KEY]
      aggregates_h = ((agg_stack.is_a?(Array) && !agg_stack.empty?) ? agg_stack.pop : nil) || NO_AGGREGATES
      cc_stack     = Thread.current[THREAD_LOCAL_CALL_COUNTS_KEY]
      cc_stack.pop if cc_stack.is_a?(Array) && !cc_stack.empty?

      # Transaction-control breadcrumbs are popped here, as part of this method's
      # existing lifecycle, rather than through a separate stop_transaction_tracking
      # call. start_request_tracking has many callers across this gem (and its own
      # specs) that only know about query tracking; requiring every one of them to
      # also remember a second, separately-paired stop call is exactly how a frame
      # gets pushed and never popped — leaking across every later request/job on
      # the same thread. Piggybacking on stop_request_tracking, which is already
      # reliably paired with every start_request_tracking call, means there is
      # nothing new for any caller to remember. A caller that wants the events
      # reads last_transaction_events immediately afterward.
      txn_stack = Thread.current[THREAD_LOCAL_TXN_EVENTS_KEY]
      Thread.current[:dead_bro_last_transaction_events] =
        ((txn_stack.is_a?(Array) && !txn_stack.empty?) ? txn_stack.pop : nil) || NO_TXN_EVENTS

      # Fold any completed EXPLAIN plans from raw queries into their aggregate entry
      raw_queries.each do |q|
        next unless q[:explain_plan]
        key = normalize_for_n_plus_one(q[:sql].to_s)
        agg = aggregates_h[key]
        agg[:explain_plan] ||= q[:explain_plan] if agg
      end

      if stack.nil? || stack.empty?
        # The stacks themselves stay on the thread for its next request.
        Thread.current[THREAD_LOCAL_ALLOC_START_KEY] = nil
        Thread.current[THREAD_LOCAL_ALLOC_RESULTS_KEY] = nil
        Thread.current[THREAD_LOCAL_BACKTRACE_KEY] = nil
        Thread.current[THREAD_LOCAL_EXPLAIN_PENDING_KEY] = nil
      end

      sorted ? sort_aggregates(aggregates_h) : aggregates_h
    end

    # The transaction-control breadcrumbs captured during the tracking window that
    # this thread's most recent stop_request_tracking call just ended. Consumes
    # (clears) the thread-local on read, not just on write: otherwise it would sit
    # pinned in Thread.current between requests (a Puma/Sidekiq thread is reused),
    # and — worse — any caller that reads it without an immediately-preceding
    # stop_request_tracking would silently get the *previous* request's
    # breadcrumbs instead of an empty result.
    def self.last_transaction_events
      Thread.current[:dead_bro_last_transaction_events].tap { Thread.current[:dead_bro_last_transaction_events] = nil } || []
    end

    # Drops every tracking frame on this thread (a request that never reached
    # stop_request_tracking, e.g. one no controller handled). Keeps the stacks.
    def self.reset_request_tracking
      Thread.current[THREAD_LOCAL_KEY]&.clear
      Thread.current[THREAD_LOCAL_CALL_COUNTS_KEY]&.clear
      Thread.current[THREAD_LOCAL_AGGREGATES_KEY]&.clear
      Thread.current[THREAD_LOCAL_TXN_EVENTS_KEY]&.clear
    end

    # Upper bound on pending EXPLAIN threads per request. Each thread checks
    # out an AR pool connection, so this must stay well below common pool
    # sizes (Rails default is 5) to avoid starving the app under a storm.
    MAX_PENDING_EXPLAINS = 3
    # Overall wall-clock we're willing to block the request thread for pending
    # EXPLAINs. Plan-only EXPLAIN is planning work (typically <10ms); if a plan
    # isn't ready by then, drop it rather than stall the request.
    EXPLAIN_WAIT_TIMEOUT_SECONDS = 0.5

    def self.wait_for_pending_explains(timeout_seconds)
      pending = Thread.current[THREAD_LOCAL_EXPLAIN_PENDING_KEY]
      return unless pending && !pending.empty?

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      pending.each do |thread|
        remaining_time = timeout_seconds - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time)
        break if remaining_time <= 0

        begin
          thread.join(remaining_time)
        rescue => e
          DeadBro.logger.debug("Error waiting for EXPLAIN plan: #{e.message}")
        end
      end
    end

    # The statement as it is sent: cut to its length cap, with its secrets
    # replaced by "?" (see SqlObfuscator). connection: the one the statement
    # ran on, which says how to read its literals.
    def self.sanitize_sql(sql, connection = nil)
      return sql unless sql.is_a?(String)

      # Cap length first — most "expensive" queries from the app's perspective
      # are big UPDATE/INSERT with long literal blobs; don't burn regex time on
      # those when we're going to truncate anyway. A super sample's SQL is cut
      # at a hundred times the length.
      max_length = DeadBro::SuperSample.limit(SANITIZE_MAX_LENGTH)
      cut = sql.length > max_length
      sql = sql[0..max_length] if cut
      # The patterns raise on invalid UTF-8 (e.g. a binary literal inlined by
      # an adapter without prepared statements).
      sql = DeadBro::Sanitizer.string(sql)
      sql = DeadBro::SqlObfuscator.obfuscate(sql, adapter_name(connection), cut: cut)
      # Added after the secrets are replaced: a string the cut fell in is
      # read up to the cut, and the statement still ends in the marker.
      cut ? "#{sql}..." : sql
    end

    # The adapter a statement ran on ("Mysql2", "PostgreSQL", ...). Rails 6.0+
    # passes the connection in the event; without it, the adapter of the
    # app's database. nil when neither is known.
    def self.adapter_name(connection)
      return connection.adapter_name if connection.respond_to?(:adapter_name)
      return nil unless defined?(::ActiveRecord::Base)

      # Neither of these checks a connection out of the pool.
      base = ::ActiveRecord::Base
      if base.respond_to?(:connection_db_config)
        base.connection_db_config.adapter
      elsif base.respond_to?(:connection_config)
        base.connection_config[:adapter]
      end
    rescue *DeadBro::CONTAINED_ERRORS
      nil
    end

    # Read-only statements we are willing to EXPLAIN. Everything else —
    # INSERT/UPDATE/DELETE, DDL, transaction control, EXPLAIN itself — is
    # rejected by not matching (allowlist, not denylist).
    EXPLAIN_ALLOWED_SQL_RE = /\A(SELECT|WITH)\b/i.freeze
    # A WITH statement can hide data-modifying CTEs (WITH x AS (DELETE ...)).
    # Plan-only EXPLAIN wouldn't run them, but keep them out entirely.
    EXPLAIN_DML_KEYWORD_RE = /\b(INSERT|UPDATE|DELETE|MERGE)\b/i.freeze

    def self.should_explain_query?(duration_ms, sql)
      return false unless DeadBro.configuration.explain_active?
      return false if duration_ms < DeadBro.configuration.slow_query_threshold_ms
      return false unless sql.is_a?(String)

      stripped = sql.strip
      stripped = stripped.chomp(";").rstrip
      return false if stripped.empty?
      # No multi-statement strings — EXPLAIN must cover exactly one statement.
      return false if stripped.include?(";")
      return false unless stripped.match?(EXPLAIN_ALLOWED_SQL_RE)
      return false if stripped.match?(/\AWITH\b/i) && stripped.match?(EXPLAIN_DML_KEYWORD_RE)

      true
    rescue
      # e.g. invalid UTF-8 in the SQL, which strip and match? raise on — when in
      # doubt, don't run anything against the customer's database.
      false
    end

    def self.start_explain_background(sql, connection_id, query_info, binds = nil)
      return unless defined?(ActiveRecord)
      return unless ActiveRecord::Base.respond_to?(:connection)

      # Cap pending EXPLAINs per request. A slow-query storm that would have
      # spawned 200 threads and starved the AR pool now drops excess plans
      # instead of cascading into a timeout.
      pending = Thread.current[THREAD_LOCAL_EXPLAIN_PENDING_KEY] ||= []
      if pending.length >= MAX_PENDING_EXPLAINS
        query_info[:explain_plan] = nil
        return
      end

      # Capture the main thread reference to append logs to the correct thread
      main_thread = Thread.current

      # Run EXPLAIN in a background thread to avoid blocking the main request.
      # We use `with_connection` so the connection returns to the pool even if
      # the thread is killed or the block raises — the previous manual
      # checkout/checkin could leak a connection under pathological paths.
      explain_thread = Thread.new do
        begin
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            final_sql = interpolate_sql_with_binds(sql, binds, connection)
            explain_sql = build_explain_query(final_sql, connection)

            adapter_name = connection.adapter_name.downcase
            result = if adapter_name == "postgresql" || adapter_name == "postgis"
              connection.select_all(explain_sql)
            else
              connection.execute(explain_sql)
            end

            explain_plan = scrub_explain_plan(format_explain_result(result, connection))
            query_info[:explain_plan] = if explain_plan && !explain_plan.to_s.strip.empty?
              explain_plan
            end
          end
        rescue => e
          # Silently fail — don't let EXPLAIN break the application. The
          # database's message can quote the statement, values included, and
          # the log entry is sent with the request.
          message = DeadBro::SqlObfuscator.obfuscate(DeadBro::Sanitizer.string(e.message))
          append_log_to_thread(main_thread, :debug, "Failed to capture EXPLAIN plan: #{message}")
          query_info[:explain_plan] = nil
        end
      end

      pending << explain_thread
    rescue => e
      # Use DeadBro.logger here since we're still in the main thread
      DeadBro.logger.debug("Failed to start EXPLAIN thread: #{e.message}")
    end

    # Quoted string literal in plan text, e.g. Filter: ((email)::text = 'a@b.com'::text).
    # '' is SQL escaping for a single quote inside a literal.
    EXPLAIN_PLAN_QUOTED_LITERAL_RE = /'(?:[^']|'')*'/.freeze

    # A plan line that repeats one of the statement's expressions, as its
    # label, the expression and the estimates that may follow it:
    # PostgreSQL's "Index Cond: (id = 42)", or
    # "-> Filter: (users.id = 42)  (cost=0.35 rows=1)" in MySQL's tree format.
    EXPLAIN_PLAN_EXPRESSION_LINE_RE = /^(.*?\b(?:Cond|Filter|Key|Call|Output): )(.*?)(\s+\(cost=.*)?$/

    # Plan text echoes the interpolated bind values in Filter / Index Cond
    # lines, bypassing sanitize_sql. Blank out quoted literals before the plan
    # is shipped, and in the lines that repeat the statement's expressions the
    # numbers a secret's column is compared with (see SqlObfuscator). The
    # other numbers are kept: ids, and the plan's own cost/row estimates.
    def self.scrub_explain_plan(plan)
      return plan unless plan.is_a?(String)

      plan = plan.gsub(EXPLAIN_PLAN_QUOTED_LITERAL_RE, "?")
      plan.gsub(EXPLAIN_PLAN_EXPRESSION_LINE_RE) do
        line = Regexp.last_match
        "#{line[1]}#{DeadBro::SqlObfuscator.obfuscate(line[2])}#{line[3]}"
      end
    rescue
      nil # Never the plan with its values in it.
    end

    # Append a log entry directly to a specific thread's log storage
    # This is used when logging from background threads to ensure logs
    # are collected with the main request thread's logs
    def self.append_log_to_thread(thread, severity, message)
      timestamp = Time.now.utc
      log_entry = {
        sev: severity.to_s,
        msg: DeadBro::Sanitizer.string(message),
        time: timestamp.iso8601(3)
      }

      # Append to the specified thread's log storage
      thread[:dead_bro_logs] ||= []
      thread[:dead_bro_logs] << log_entry

      # Also print the message immediately (using current thread's logger)
      begin
        if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
          formatted_message = "[DeadBro] #{timestamp.iso8601(3)} #{severity.to_s.upcase}: #{message}"
          case severity
          when :debug
            Rails.logger.debug(formatted_message)
          when :info
            Rails.logger.info(formatted_message)
          when :warn
            Rails.logger.warn(formatted_message)
          when :error
            Rails.logger.error(formatted_message)
          when :fatal
            Rails.logger.fatal(formatted_message)
          end
        else
          # Fallback to stdout
          $stdout.puts("[DeadBro] #{timestamp.iso8601(3)} #{severity.to_s.upcase}: #{message}")
        end
      rescue
        # Never let logging break the application
        $stdout.puts("[DeadBro] #{severity.to_s.upcase}: #{message}")
      end
    end

    def self.build_explain_query(sql, connection)
      adapter_name = connection.adapter_name.downcase

      # Plan-only EXPLAIN everywhere. EXPLAIN ANALYZE *executes* the statement
      # on PostgreSQL and MySQL 8 — a monitoring agent must never re-run
      # customer queries, so ANALYZE is deliberately not used for any adapter.
      case adapter_name
      when "sqlite3"
        "EXPLAIN QUERY PLAN #{sql}"
      else
        "EXPLAIN #{sql}"
      end
    end

    def self.interpolate_sql_with_binds(sql, binds, connection)
      return sql if binds.nil? || binds.empty?
      return sql unless connection

      interpolated_sql = sql.dup

      # Handle $1, $2 style placeholders (PostgreSQL)
      if interpolated_sql.include?("$1")
        binds.each_with_index do |val, index|
          # Get value from bind param (handle both raw values and ActiveRecord::Relation::QueryAttribute)
          value = val
          if val.respond_to?(:value_for_database)
            value = val.value_for_database
          elsif val.respond_to?(:value)
            value = val.value
          end

          quoted_value = connection.quote(value)
          interpolated_sql = interpolated_sql.gsub("$#{index + 1}", quoted_value)
        end
      elsif interpolated_sql.include?("?")
        # Handle ? style placeholders (MySQL, SQLite)
        # We need to replace ? one by one in order
        binds.each do |val|
          # Get value from bind param
          value = val
          if val.respond_to?(:value_for_database)
            value = val.value_for_database
          elsif val.respond_to?(:value)
            value = val.value
          end

          quoted_value = connection.quote(value)
          interpolated_sql = interpolated_sql.sub("?", quoted_value)
        end
      end

      interpolated_sql
    end

    def self.format_explain_result(result, connection)
      adapter_name = connection.adapter_name.downcase

      case adapter_name
      when "postgresql", "postgis"
        # PostgreSQL returns ActiveRecord::Result from select_all
        if result.respond_to?(:rows)
          # ActiveRecord::Result object - rows is an array of arrays
          # Each row is [query_plan_string]
          plan_text = result.rows.map { |row| row.is_a?(Array) ? row.first.to_s : row.to_s }.join("\n")
          return plan_text unless plan_text.strip.empty?
        end

        # Try alternative methods to extract the plan
        if result.respond_to?(:each) && result.respond_to?(:columns)
          # ActiveRecord::Result with columns
          plan_column = result.columns.find { |col| col.downcase.include?("plan") || col.downcase.include?("query") } || result.columns.first
          plan_text = result.map { |row|
            if row.is_a?(Hash)
              row[plan_column] || row[plan_column.to_sym] || row.values.first
            else
              row
            end
          }.join("\n")
          return plan_text unless plan_text.strip.empty?
        end

        if result.is_a?(Array)
          # Array of hashes or arrays
          plan_text = result.map do |row|
            if row.is_a?(Hash)
              row["QUERY PLAN"] || row["query plan"] || row[:query_plan] || row.values.first.to_s
            elsif row.is_a?(Array)
              row.first.to_s
            else
              row.to_s
            end
          end.join("\n")
          return plan_text unless plan_text.strip.empty?
        end

        # Fallback to string representation
        result.to_s
      when "mysql", "mysql2", "trilogy"
        # MySQL returns Mysql2::Result object which needs to be converted to array
        if result.respond_to?(:to_a)
          # Convert Mysql2::Result to array of hashes
          rows = result.to_a
          rows.map { |row| row.is_a?(Hash) ? row.values.join(" | ") : row.to_s }.join("\n")
        elsif result.is_a?(Array)
          result.map { |row| row.is_a?(Hash) ? row.values.join(" | ") : row.to_s }.join("\n")
        else
          result.to_s
        end
      when "sqlite3"
        # SQLite returns rows
        if result.is_a?(Array)
          result.map { |row| row.is_a?(Hash) ? row.values.join(" | ") : row.to_s }.join("\n")
        else
          result.to_s
        end
      else
        # Generic fallback
        result.to_s
      end
    rescue
      # Fallback to string representation
      result.to_s
    end

    APP_BACKTRACE_MAX_FRAMES = 25
    APP_BACKTRACE_SENSITIVE_RE = /\/[^\/]*(password|secret|key|token)[^\/]*\//i

    # Cheap app-only backtrace for the current query. Uses caller_locations
    # (lazy frame objects, no string allocations until we render) and keeps
    # only frames under app/ (filtering vendor/). Returns at most N frames of
    # the nearest 100 (both a hundred times as many in a super sample).
    def self.capture_app_backtrace
      locations = caller_locations(1, DeadBro::SuperSample.limit(100)) || []
      max_frames = DeadBro::SuperSample.limit(APP_BACKTRACE_MAX_FRAMES)
      frames = []
      locations.each do |loc|
        path = loc.path.to_s
        next unless path.include?("app/")
        next if path.include?("/vendor/")
        frames << "#{path}:#{loc.lineno}:in `#{loc.label}'".gsub(APP_BACKTRACE_SENSITIVE_RE, "/[FILTERED]/")
        break if frames.length >= max_frames
      end
      frames
    rescue
      []
    end

    def self.safe_query_trace(data, captured_backtrace = nil)
      return [] unless data.is_a?(Hash)

      # Build trace from available data fields
      trace = []

      # Use filename, line, and method if available
      if data[:filename] && data[:line] && data[:method]
        trace << "#{data[:filename]}:#{data[:line]}:in `#{data[:method]}'"
      end

      # Use the captured backtrace from when the query started (most accurate)
      if captured_backtrace && captured_backtrace.is_a?(Array) && !captured_backtrace.empty?
        # Filter to only include frames that contain "app/" (application code)
        app_frames = captured_backtrace.select do |frame|
          frame.include?("app/") && !frame.include?("/vendor/")
        end

        caller_trace = app_frames.map do |line|
          # Remove any potential sensitive information from file paths
          line.gsub(/\/[^\/]*(password|secret|key|token)[^\/]*\//i, "/[FILTERED]/")
        end

        trace.concat(caller_trace)
      else
        # Fallback: try to get backtrace from current context
        begin
          # Get all available frames - we'll filter to find application code
          all_frames = Thread.current.backtrace || []

          if all_frames.empty?
            # Fallback to caller_locations if backtrace is empty
            locations = caller_locations(1, 50)
            all_frames = locations.map { |loc| "#{loc.path}:#{loc.lineno}:in `#{loc.label}'" } if locations
          end

          # Filter to only include frames that contain "app/" (application code)
          app_frames = all_frames.select do |frame|
            frame.include?("app/") && !frame.include?("/vendor/")
          end

          caller_trace = app_frames.map do |line|
            line.gsub(/\/[^\/]*(password|secret|key|token)[^\/]*\//i, "/[FILTERED]/")
          end

          trace.concat(caller_trace)
        rescue
          # If backtrace fails, try caller as fallback
          begin
            caller_stack = caller(20, 50) # Get more frames to find app/ frames
            app_frames = caller_stack.select { |frame| frame.include?("app/") && !frame.include?("/vendor/") }
            caller_trace = app_frames.map do |line|
              line.gsub(/\/[^\/]*(password|secret|key|token)[^\/]*\//i, "/[FILTERED]/")
            end
            trace.concat(caller_trace)
          rescue
            # If caller also fails, we still have the immediate location
          end
        end
      end

      # If we have a backtrace in the data, use it (but it's usually nil for SQL events)
      if data[:backtrace] && data[:backtrace].is_a?(Array)
        # Filter to only include frames that contain "app/"
        app_backtrace = data[:backtrace].select do |line|
          line.is_a?(String) && line.include?("app/") && !line.include?("/vendor/")
        end

        backtrace_trace = app_backtrace.map do |line|
          case line
          when String
            line.gsub(/\/[^\/]*(password|secret|key|token)[^\/]*\//i, "/[FILTERED]/")
          else
            line.to_s
          end
        end
        trace.concat(backtrace_trace)
      end

      # Remove duplicates and return all app/ frames (no limit)
      trace.uniq.map do |line|
        case line
        when String
          # Remove any potential sensitive information from file paths
          line.gsub(/\/[^\/]*(password|secret|key|token)[^\/]*\//i, "/[FILTERED]/")
        else
          line.to_s
        end
      end
    rescue
      []
    end
  end
end

module DeadBro
  # Listener that records GC allocation deltas per SQL event id. Single-key
  # GC.stat reads: a bare GC.stat builds a ~45-entry Hash on every query.
  class SqlAllocListener
    def start(name, id, payload)
      map = (Thread.current[DeadBro::SqlSubscriber::THREAD_LOCAL_ALLOC_START_KEY] ||= {})
      map[id] = GC.stat(:total_allocated_objects) if defined?(GC) && GC.respond_to?(:stat)
      # Backtraces used to be captured here for every SQL event, which was
      # dominating CPU on N+1-heavy requests (100s of full Thread#backtrace
      # allocations). The main subscriber now captures a trimmed backtrace
      # lazily — and only when a query exceeds slow_query_threshold_ms.
    rescue *DeadBro::CONTAINED_ERRORS
    end

    def finish(name, id, payload)
      start_map = Thread.current[DeadBro::SqlSubscriber::THREAD_LOCAL_ALLOC_START_KEY]
      return unless start_map && start_map.key?(id)

      start_count = start_map.delete(id)
      end_count = begin
        GC.stat(:total_allocated_objects)
      rescue
        nil
      end
      return unless start_count && end_count

      delta = end_count - start_count
      results = (Thread.current[DeadBro::SqlSubscriber::THREAD_LOCAL_ALLOC_RESULTS_KEY] ||= {})
      results[id] = delta
    rescue *DeadBro::CONTAINED_ERRORS
    end
  end
end
