# frozen_string_literal: true

require "thread"

module DeadBro
  # Background worker pool that runs HTTP posts for Client off the request
  # thread. Replaces the previous `Thread.new` per metric. One shared pool per
  # process; re-initializes after fork (Puma, Unicorn).
  class Dispatcher
    DEFAULT_QUEUE_SIZE = 500
    DEFAULT_WORKERS = 2
    SHUTDOWN = Object.new
    # A worker still on one job after this long is killed and replaced. Each
    # upload already has its own deadline (Client::UPLOAD_DEADLINE_PADDING_SECONDS);
    # this is the backstop for a job that outlives it anyway.
    STUCK_JOB_SECONDS = 120
    JOB_STARTED_AT = :dead_bro_job_started_at

    class << self
      def instance
        @instance ||= new
      end

      # Exposed for tests.
      def reset!
        @instance&.shutdown
        @instance = nil
      end

      # The process's counts, read without booting a pool in a process that
      # never dispatched anything (a console, a rake task, a preloading master).
      def dropped_count
        @instance ? @instance.dropped_count : 0
      end

      def stuck_count
        @instance ? @instance.stuck_count : 0
      end

      # Test hook — when true, `dispatch` runs the block inline on the caller
      # thread instead of handing it to a worker. Keeps specs deterministic
      # without having to stub `Thread.new` or poll for queue drain.
      attr_accessor :inline
    end

    def initialize(queue_size: DEFAULT_QUEUE_SIZE, workers: DEFAULT_WORKERS)
      @queue_size = queue_size
      @worker_count = workers
      @mutex = Mutex.new
      @dropped = 0
      @stuck = 0
      @shutting_down = false
      boot_workers(Process.pid)
      restart_monitor
      install_at_exit_hook
    end

    # Schedule work for background execution: a block, or any object that
    # responds to #call (lets a caller on the host's request thread hand over a
    # job without allocating a Proc for it). Never blocks the caller: if the
    # queue is full the job is dropped and `dropped_count` is incremented.
    def dispatch(job = nil, &block)
      job ||= block
      return false unless job
      return false if @shutting_down

      if self.class.inline
        begin
          job.call
        rescue
          # Match worker semantics — swallow job errors.
        end
        return true
      end

      ensure_workers_alive!
      @queue.push(job, true) # non-blocking
      true
    rescue ThreadError
      @mutex.synchronize { @dropped += 1 }
      false
    end

    def dropped_count
      @mutex.synchronize { @dropped }
    end

    # Workers killed and replaced because a job ran past STUCK_JOB_SECONDS.
    def stuck_count
      @mutex.synchronize { @stuck }
    end

    def shutdown
      return if @shutting_down
      @shutting_down = true
      workers = @workers || []
      workers.length.times do
        begin
          @queue.push(SHUTDOWN)
        rescue
        end
      end
      workers.each do |t|
        begin
          t.join(2)
        rescue
        end
      end
    end

    private

    def boot_workers(pid)
      @pid = pid
      @queue = SizedQueue.new(@queue_size)
      @workers = Array.new(@worker_count) { start_worker }
    end

    # A pool is booted in a forked process (a preloaded Puma or Unicorn
    # worker) when it first sends something, and the monitor thread, which
    # reports what this pool drops, stayed in the parent. Called without
    # @mutex held: the monitor reads this pool's counts.
    def restart_monitor
      DeadBro.monitor&.restart_after_fork
    end

    def start_worker
      t = Thread.new { run }
      begin
        t.name = "dead_bro-dispatcher"
      rescue
      end
      t.abort_on_exception = false
      t
    end

    # Runs on every dispatch, so it doubles as the watchdog: a worker stuck on
    # one job is noticed the next time the host sends anything.
    def ensure_workers_alive!
      return if pool_healthy?

      forked = false
      @mutex.synchronize do
        return if pool_healthy?

        if @pid != Process.pid || @workers.nil?
          # Post-fork (new PID) — bring up a fresh pool.
          boot_workers(Process.pid)
          forked = true
        else
          @workers = @workers.map do |t|
            if !t.alive?
              start_worker
            elsif stuck?(t)
              @stuck += 1
              begin
                t.kill
              rescue
              end
              start_worker
            else
              t
            end
          end
        end
        @shutting_down = false
      end
      restart_monitor if forked
    end

    def pool_healthy?
      @pid == Process.pid && @workers && @workers.all? { |t| t.alive? && !stuck?(t) }
    end

    def stuck?(thread)
      started_at = thread.thread_variable_get(JOB_STARTED_AT)
      return false unless started_at

      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at > STUCK_JOB_SECONDS
    end

    def install_at_exit_hook
      at_exit { shutdown }
    rescue
    end

    def run
      loop do
        job = @queue.pop
        break if job.equal?(SHUTDOWN)
        begin
          Thread.current.thread_variable_set(JOB_STARTED_AT, Process.clock_gettime(Process::CLOCK_MONOTONIC))
          job.call
        rescue
          # Never let a job crash the worker.
        ensure
          Thread.current.thread_variable_set(JOB_STARTED_AT, nil)
        end
      end
    end
  end
end
