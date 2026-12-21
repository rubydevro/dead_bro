# frozen_string_literal: true

module DeadBro
  module GcTracker
    THREAD_KEY = :dead_bro_gc_start

    # Read one key at a time: GC.stat(:key) returns an Integer and allocates
    # nothing, where a bare GC.stat builds a ~45-entry Hash. Keys the running
    # Ruby doesn't report are left out (heap_sorted_pages is gone since 3.4).
    BASE_KEYS = %i[minor_gc_count major_gc_count total_allocated_objects heap_allocated_pages heap_sorted_pages].freeze
    MEMORY_KEYS = %i[heap_live_slots malloc_increase_bytes oldmalloc_increase_bytes].freeze

    def self.start_request_tracking
      Thread.current[THREAD_KEY] = snapshot
    end

    def self.stop_request_tracking
      before = Thread.current[THREAD_KEY]
      return {} if before.nil? || before.empty?
      diff(before, snapshot)
    ensure
      Thread.current[THREAD_KEY] = nil
    end

    # The request's start snapshot, removed from the thread (nil when there is
    # none). The caller diffs it against its own end snapshot.
    def self.take_start
      Thread.current[THREAD_KEY]
    ensure
      Thread.current[THREAD_KEY] = nil
    end

    def self.snapshot
      return {} unless defined?(GC) && GC.respond_to?(:stat)

      base = {}
      base_keys.each { |key| base[key] = GC.stat(key) }
      base[:gc_time_ns] = GC.respond_to?(:total_time) ? GC.total_time : nil

      # Memory-tracking enrichment (a few extra single-key reads). Only the
      # base GC pressure fields above are truly always-on.
      if memory_tracking_enabled?
        # Live heap slots, process-wide. How to read their delta is explained
        # in self.diff below.
        # Bytes malloc'd outside the Ruby object heap (big strings/buffers, e.g.
        # parsed JSON response bodies) are point-in-time gauges reset by GC, so
        # diff reports their request-end value.
        memory_keys.each { |key| base[key] = GC.stat(key) }
        # The GC's phase right after those counters were read: :none, :marking
        # or :sweeping. See self.diff below.
        base[:gc_state] = gc_state
      end

      base
    rescue
      {}
    end

    def self.base_keys
      @base_keys ||= supported_keys(BASE_KEYS)
    end

    def self.memory_keys
      @memory_keys ||= supported_keys(MEMORY_KEYS)
    end

    def self.supported_keys(keys)
      reported = GC.stat.keys
      keys.select { |key| reported.include?(key) }.freeze
    end

    # A single-key read: no hash is built. nil where the VM doesn't report it.
    def self.gc_state
      GC.latest_gc_info(:state) if GC.respond_to?(:latest_gc_info)
    rescue
      nil
    end

    def self.diff(before, after)
      return {} if before.empty? || after.empty?
      gc_time_ms = if before[:gc_time_ns] && after[:gc_time_ns]
        ((after[:gc_time_ns] - before[:gc_time_ns]) / 1_000_000.0).round(3)
      end
      result = {
        minor_gc_runs: (after[:minor_gc_count] || 0) - (before[:minor_gc_count] || 0),
        major_gc_runs: (after[:major_gc_count] || 0) - (before[:major_gc_count] || 0),
        allocated_objects: (after[:total_allocated_objects] || 0) - (before[:total_allocated_objects] || 0),
        gc_time_ms: gc_time_ms
      }

      # Present only when the enrichment was captured (memory tracking enabled).
      if after.key?(:heap_live_slots) || before.key?(:heap_live_slots)
        # Signed net change in live slots over the request. Like allocated_objects
        # it is process-wide: every thread's allocations and frees count. It only
        # separates transient churn from retention once a GC in the window has
        # finished: without one, slots are freed only by the lazy sweep of an
        # earlier GC, and a GC still running when the window closes hasn't freed
        # all its garbage yet. It goes negative when more is freed than
        # allocated. Read it together with minor_gc_runs/major_gc_runs and
        # gc_state_at_end.
        result[:heap_live_slots_growth] = (after[:heap_live_slots] || 0) - (before[:heap_live_slots] || 0)
        # The GC's phase when the window closed: "none" once the last GC has
        # finished, "marking" or "sweeping" while it's still running (Ruby marks
        # and sweeps in steps between allocations).
        result[:gc_state_at_end] = after[:gc_state].to_s if after[:gc_state]
        # Off-heap malloc pressure pending at request end (see snapshot).
        result[:malloc_increase_bytes] = after[:malloc_increase_bytes] || 0
        result[:oldmalloc_increase_bytes] = after[:oldmalloc_increase_bytes] || 0
      end

      result
    rescue
      {}
    end

    def self.memory_tracking_enabled?
      DeadBro.configuration.memory_tracking_enabled
    rescue
      false
    end
  end
end
