# frozen_string_literal: true

module DeadBro
  # Records the lines the app writes through Rails.logger while a tracked
  # request or job runs, so they are sent with its sample like the lines
  # written through DeadBro.logger. Only while the app's rails_logs_enabled
  # setting is on: until then Rails.logger stays exactly as the app built it.
  module RailsLogs
    # Set on a thread while the lines it logs are recorded.
    ACTIVE_KEY = :dead_bro_rails_logs

    # ::Logger's severities by their number, which is also the names of its
    # methods.
    SEVERITIES = %w[debug info warn error fatal unknown].freeze
    UNKNOWN = 5

    # What Rails.logger is extended with (see .install). Every method hands the
    # call on to the logger's own with the arguments it got; on a thread that
    # records, the line is noted first.
    module Hook
      # ::Logger#add(severity, message = nil, progname = nil) and its alias.
      %w[add log].each do |name|
        class_eval <<~RUBY, __FILE__, __LINE__ + 1
          ruby2_keywords def #{name}(*args, &block)
            return super unless Thread.current[ACTIVE_KEY]

            RailsLogs.around(self, args[0], args[1], args[2], block) { |blk| super(*args, &blk) }
          end
        RUBY
      end

      # ::Logger#info(progname = nil) and the others: without a block, the
      # argument is the line.
      SEVERITIES.each_with_index do |name, severity|
        class_eval <<~RUBY, __FILE__, __LINE__ + 1
          ruby2_keywords def #{name}(*args, &block)
            return super unless Thread.current[ACTIVE_KEY]

            RailsLogs.around(self, #{severity}, nil, args[0], block) { |blk| super(*args, &blk) }
          end
        RUBY
      end
    end

    class << self
      # Called when a tracked request or job starts on this thread.
      def start
        return unless DeadBro.configuration.rails_logs_enabled

        Thread.current[ACTIVE_KEY] = true if install
      rescue *DeadBro::CONTAINED_ERRORS
      end

      def stop
        Thread.current[ACTIVE_KEY] = nil
      end

      # Runs the block without recording what it logs: for the lines DeadBro
      # itself writes to the app's log.
      def without_capture
        return yield unless Thread.current[ACTIVE_KEY]

        begin
          Thread.current[ACTIVE_KEY] = nil
          yield
        ensure
          Thread.current[ACTIVE_KEY] = true
        end
      end

      # Puts Hook on the app's Rails.logger; an app can replace its logger, so
      # this is asked for every request and job. True when its lines can be
      # recorded.
      def install
        logger = ::Rails.logger if defined?(::Rails) && ::Rails.respond_to?(:logger)
        return false if logger.nil?
        return true if Hook === logger
        return false unless hookable?(logger)

        logger.extend(Hook)
        true
      end

      # One logging call, as the logger got it. ::Logger#add: without a message
      # the block's result is the line, and without a block the progname is.
      # Yields the block to hand on to the logger: the caller's own, or one
      # returning what it returned here, so the app's block still runs once.
      def around(logger, severity, message, fallback, block)
        severity = UNKNOWN if severity.nil?
        return yield(block) unless written?(logger, severity)

        if message.nil?
          if block
            message = block.call
            block = proc { message }
          else
            message = fallback
          end
        end
        record(severity, message)

        # Off while the logger works: ::Logger#info calls #add, and a broadcast
        # may reach another logger that has this hook.
        Thread.current[ACTIVE_KEY] = nil
        begin
          yield(block)
        ensure
          Thread.current[ACTIVE_KEY] = true
        end
      end

      private

      # A Ruby Logger (ActiveSupport::Logger is one) or Rails' BroadcastLogger.
      # Any other logger is left alone: its methods take other arguments.
      def hookable?(logger)
        known = (defined?(::Logger) && ::Logger === logger) ||
          (defined?(::ActiveSupport::BroadcastLogger) && ::ActiveSupport::BroadcastLogger === logger)
        !!known && !logger.frozen?
      end

      # Whether the logger writes a line of this severity. Its level includes
      # one set for the thread (Rails.logger.silence).
      def written?(logger, severity)
        level = logger.level
        severity.is_a?(Integer) && level.is_a?(Integer) && severity >= level
      rescue *DeadBro::CONTAINED_ERRORS
        false
      end

      def record(severity, message)
        text = text_of(message)
        DeadBro.logger.capture(SEVERITIES[severity] || SEVERITIES[UNKNOWN], text) if text
      rescue *DeadBro::CONTAINED_ERRORS
        # The app's logger still writes a line that can't be recorded.
      end

      # The line as text. An object that isn't plain data is named by its
      # class: the app's formatter decides how its log shows it, and calling
      # #inspect on it here as well would run its code a second time (a
      # relation would load its records again).
      def text_of(message)
        case message
        when ::String then message
        when ::Exception then "#{message.message} (#{message.class})"
        when ::Hash, ::Array, ::Symbol, ::Numeric, true, false then message.inspect
        when nil then nil
        else "#<#{message.class}>"
        end
      end
    end
  end
end
