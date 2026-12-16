# frozen_string_literal: true

module DeadBro
  class Monitor
    SLEEP_INTERVAL_SECONDS = 60

    def initialize(client: DeadBro.client)
      @client = client
      @thread = nil
      @running = false
      @stop_mutex = Mutex.new
      @stop_cv = ConditionVariable.new
      # The process's dropped payloads as of the last report DeadBro took.
      @reported_drops = {}
    end

    # `after_fork`: the thread is starting again in a forked process (see
    # #restart_after_fork).
    def start(after_fork: false)
      # Live thread already running — nothing to do.
      return if @running && @thread&.alive?

      # Reset: handles post-fork where @running=true but the thread is dead.
      @running = false

      return unless DeadBro.configuration.enabled

      @running = true
      @thread = Thread.new do
        Thread.current.abort_on_exception = false

        if after_fork
          # The settings came over with the fork, and the first tick is a full
          # interval away: a process forked for a single job is gone by then
          # and sends nothing more than it did.
          nap
        else
          # Fetch initial settings before the first collection tick so processes
          # that haven't yet posted any metrics (e.g. Sidekiq at boot) still get
          # monitor_enabled and other remote settings from the backend.
          begin
            @client.post_heartbeat(sync: true)
          rescue => e
            log_error("Error fetching initial settings: #{e.message}")
          end
        end

        loop do
          break unless @running

          begin
            report_dropped_payloads
          rescue => e
            log_error("Error reporting dropped payloads: #{e.message}")
          end

          begin
            # Only when the client would send the stats: with no API key
            # (development, tests, rake tasks such as assets:precompile), the
            # monitor off in the app's settings (the default) or tracking
            # disabled, collecting would query the job backend and the
            # database every minute for nothing. The thread keeps running, so
            # a key set later or the monitor turned on takes effect.
            collect_and_send_stats if @client.monitor_stats_wanted?
          rescue => e
            log_error("Error collecting stats: #{e.message}")
          end

          nap
        end
      end

      @thread
    end

    def stop
      @running = false
      @stop_mutex.synchronize { @stop_cv.broadcast }
      @thread&.join(5) # Safety timeout in case the thread is mid-flight
      @thread = nil
    end

    # Threads don't survive a fork: a process forked from one where the
    # monitor was running (a preloaded Puma or Unicorn worker) starts it
    # again. What the parent had dropped is the parent's to report.
    def restart_after_fork
      @stop_mutex.synchronize do
        next unless @running && !@thread&.alive?

        @reported_drops = @client.dropped_payloads
        start(after_fork: true)
      end
    end

    private

    # Interruptible sleep — stop() signals the CV so shutdown doesn't block up
    # to a full minute. Still naps the full interval during normal operation.
    def nap
      @stop_mutex.synchronize do
        @stop_cv.wait(@stop_mutex, SLEEP_INTERVAL_SECONDS) if @running
      end
    end

    # Tells DeadBro, with a heartbeat, how many payloads this process dropped
    # since its last report: nothing is sent while there are none. The
    # heartbeat goes out from this thread, and the counts are only taken as
    # reported once DeadBro has answered it, so a report that didn't arrive
    # is sent again with the next tick's.
    def report_dropped_payloads
      totals = @client.dropped_payloads
      unreported = totals.to_h { |cause, total| [cause, total - @reported_drops.fetch(cause, 0)] }
      unreported.select! { |_cause, count| count.positive? }
      return if unreported.empty?

      @reported_drops = totals if @client.post_heartbeat(sync: true, dropped_payloads: unreported)
    end

    def collect_and_send_stats
      payload = {
        environment: DeadBro.env,
        host: DeadBro.safe_hostname,
        pid: Process.pid,
        process_kind: DeadBro.process_kind,
        current_time: Time.now.utc.iso8601,
        jobs: DeadBro::Collectors::Jobs.collect,
        network: DeadBro::Collectors::Network.collect
      }

      if DeadBro.configuration.respond_to?(:enable_db_stats) && DeadBro.configuration.enable_db_stats
        payload[:db] = safe_collect { DeadBro::Collectors::Database.collect }
      end

      if DeadBro.configuration.respond_to?(:enable_process_stats) && DeadBro.configuration.enable_process_stats
        payload[:process] = safe_collect { DeadBro::Collectors::ProcessInfo.collect }
      end

      if DeadBro.configuration.respond_to?(:enable_system_stats) && DeadBro.configuration.enable_system_stats
        payload[:system] = safe_collect { DeadBro::Collectors::System.collect }
      end
      @client.post_monitor_stats(payload)
    end

    def log_error(message)
      msg = "[DeadBro::Monitor] #{message}"
      if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
        Rails.logger.error(msg)
      else
        warn(msg)
      end
    end

    def safe_collect
      yield
    rescue => e
      {error_class: e.class.name, error_message: e.message.to_s[0, 500]}
    end
  end
end
