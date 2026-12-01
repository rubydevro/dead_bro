# frozen_string_literal: true

module DeadBro
  # Tells whether the process is close to its open-file limit, so DeadBro can
  # stop opening sockets for its own uploads while the host app needs every
  # file descriptor it has left. Near the limit, a socket closed and reopened
  # under load can end up sharing a descriptor number with another file.
  module FdPressure
    HIGH_RATIO = 0.9
    CACHE_SECONDS = 5.0
    FD_DIRS = ["/proc/self/fd", "/dev/fd"].freeze

    @mutex = Mutex.new
    @cached = nil # [high?, checked_at_monotonic]

    class << self
      def high?
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        cached = @cached
        return cached[0] if cached && (now - cached[1]) < CACHE_SECONDS

        value = compute
        @mutex.synchronize { @cached = [value, now] }
        value
      rescue
        false
      end

      def reset!
        @mutex.synchronize { @cached = nil }
      end

      # Descriptors open in this process, or nil where that can't be read.
      def open_fd_count
        dir = FD_DIRS.find { |d| File.directory?(d) }
        return nil unless dir

        # Listing the directory opens one descriptor itself; don't count it.
        Dir.children(dir).size - 1
      end

      private

      def compute
        limit = soft_limit
        return false unless limit

        count = begin
          open_fd_count
        rescue Errno::EMFILE, Errno::ENFILE
          # Not even one descriptor left to list the others with.
          return true
        end
        return false unless count

        count >= limit * HIGH_RATIO
      end

      def soft_limit
        soft, _hard = Process.getrlimit(:NOFILE)
        return nil if soft.nil? || soft <= 0 || soft == Process::RLIM_INFINITY

        soft
      rescue NotImplementedError, ArgumentError, SystemCallError, NameError
        nil
      end
    end
  end
end
