# frozen_string_literal: true

module DeadBro
  class Logger
    SEVERITY_LEVELS = {
      debug: 0,
      info: 1,
      warn: 2,
      error: 3,
      fatal: 4
    }.freeze

    # ANSI color codes
    COLOR_RESET = "\033[0m"
    COLOR_DEBUG = "\033[36m"  # Cyan
    COLOR_INFO = "\033[32m"   # Green
    COLOR_WARN = "\033[33m"   # Yellow
    COLOR_ERROR = "\033[31m" # Red
    COLOR_FATAL = "\033[35m"  # Magenta

    # Hard cap per-thread buffer size. Prevents unbounded growth when a
    # request/job logs a lot, or when tracking never gets a chance to flush
    # (e.g. code running outside a request lifecycle). A super sample
    # (DeadBro::SuperSample) keeps a hundred times as many.
    MAX_LOG_ENTRIES = 500
    NO_LOGS = [].freeze

    # The longest line kept of what the app writes through Rails.logger (see
    # #capture); a longer one is cut.
    MAX_CAPTURED_LINE_LENGTH = 1_000

    # Rails colors its own lines in development.
    ANSI_COLOR = /\e\[[0-9;]*m/

    def initialize
      @thread_logs_key = :dead_bro_logs
      @thread_logs_dropped_key = :dead_bro_logs_dropped
    end

    def debug(message)
      log(:debug, message)
    end

    def info(message)
      log(:info, message)
    end

    def warn(message)
      log(:warn, message)
    end

    def error(message)
      log(:error, message)
    end

    def fatal(message)
      log(:fatal, message)
    end

    # Get all logs for the current thread, as a copy: payloads are encoded later,
    # on the dispatcher, while the thread keeps logging into its buffer. If the
    # buffer was capped, append a synthetic marker entry so downstream consumers
    # know entries were dropped.
    def logs
      entries = Thread.current[@thread_logs_key]
      return NO_LOGS if entries.nil? || entries.empty?
      dropped = Thread.current[@thread_logs_dropped_key] || 0
      return entries.dup if dropped.zero?

      entries + [{
        sev: "warn",
        msg: "[DeadBro::Logger] #{dropped} log entries dropped (buffer cap #{MAX_LOG_ENTRIES})",
        time: Time.now.utc.iso8601(3)
      }]
    end

    # Clear logs for the current thread. The buffer is created by the first
    # log line (see #log), so a request that logs nothing allocates nothing;
    # an earlier buffer handed to a payload is left as it was.
    def clear
      Thread.current[@thread_logs_key] = nil
      Thread.current[@thread_logs_dropped_key] = nil
    end

    # A line the app wrote through its own logger (see DeadBro::RailsLogs),
    # kept with the lines written through this one. Not printed: the app's
    # logger is writing it.
    def capture(severity, message)
      message = DeadBro::Sanitizer.string(message)
      message = message.gsub(ANSI_COLOR, "") if message.include?("\e")
      return unless message.match?(/\S/)

      append(severity.to_s, DeadBro::SuperSample.cut(message, MAX_CAPTURED_LINE_LENGTH, "…"), Time.now.utc)
    end

    private

    def log(severity, message)
      timestamp = Time.now.utc
      # Messages often interpolate request data; scrubbed here so one bad byte
      # doesn't send the payload down the client's slow retry path.
      message = DeadBro::Sanitizer.string(message)
      append(severity.to_s, message, timestamp)

      # Print the message immediately. Not recorded on its way through the
      # app's logger: it is already in the buffer.
      DeadBro::RailsLogs.without_capture { print_log(severity, message, timestamp) }
    end

    def append(severity, message, timestamp)
      buffer = (Thread.current[@thread_logs_key] ||= [])
      if buffer.length >= DeadBro::SuperSample.limit(MAX_LOG_ENTRIES)
        Thread.current[@thread_logs_dropped_key] =
          (Thread.current[@thread_logs_dropped_key] || 0) + 1
      else
        buffer << {
          sev: severity,
          msg: message,
          time: timestamp.iso8601(3) # Include milliseconds for better precision
        }
      end
    end

    def print_log(severity, message, timestamp)
      formatted_message = format_log_message(severity, message, timestamp)

      if defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger
        # Use Rails logger if available (Rails handles its own color formatting)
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
        # Fallback to stdout with colors
        colored_message = format_log_message_with_color(severity, message, timestamp)
        $stdout.puts(colored_message)
      end
    rescue
      # Never let logging break the application
      $stdout.puts("[DeadBro] #{severity.to_s.upcase}: #{message}")
    end

    def format_log_message(severity, message, timestamp)
      "[DeadBro] #{timestamp.iso8601(3)} #{severity.to_s.upcase}: #{message}"
    end

    def format_log_message_with_color(severity, message, timestamp)
      color = color_for_severity(severity)
      severity_str = severity.to_s.upcase
      "#{color}[DeadBro] #{timestamp.iso8601(3)} #{severity_str}: #{message}#{COLOR_RESET}"
    end

    def color_for_severity(severity)
      case severity
      when :debug
        COLOR_DEBUG
      when :info
        COLOR_INFO
      when :warn
        COLOR_WARN
      when :error
        COLOR_ERROR
      when :fatal
        COLOR_FATAL
      else
        COLOR_RESET
      end
    end
  end
end
