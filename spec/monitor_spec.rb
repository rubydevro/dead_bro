# frozen_string_literal: true

require "spec_helper"

RSpec.describe DeadBro::Monitor do
  let(:client) { instance_double(DeadBro::Client) }
  let(:monitor) { described_class.new(client: client) }

  before do
    # Reset configuration
    DeadBro.reset_configuration!
    DeadBro.configuration.monitor_enabled = true
    DeadBro.configuration.enabled = true
    DeadBro.configuration.api_key = "test-api-key"
    allow(client).to receive(:post_heartbeat)
    allow(client).to receive(:monitor_stats_wanted?).and_return(true)
    allow(client).to receive(:dropped_payloads).and_return(no_drops)
  end

  let(:no_drops) { {queue_full: 0, unserializable: 0, stuck_upload: 0} }

  # Runs the monitor until its first tick has asked the client whether the
  # stats would be sent (the stub pushes to asked), then stops it: stop waits
  # for the tick to finish.
  def run_first_tick(monitor, asked)
    monitor.start
    Timeout.timeout(2) { asked.pop }
  ensure
    monitor.stop
  end

  def answer_monitor_stats_wanted(client, wanted, asked)
    allow(client).to receive(:monitor_stats_wanted?) do
      asked << true
      wanted
    end
  end

  after do
    monitor.stop if monitor.instance_variable_get(:@running)
    DeadBro.reset_configuration!
  end

  describe "#initialize" do
    it "initializes with a client" do
      expect(monitor.instance_variable_get(:@client)).to eq(client)
      expect(monitor.instance_variable_get(:@thread)).to be_nil
      expect(monitor.instance_variable_get(:@running)).to be false
    end

    it "uses DeadBro.client by default" do
      monitor = described_class.new
      expect(monitor.instance_variable_get(:@client)).to eq(DeadBro.client)
    end
  end

  describe "#start" do
    it "does not start if already running with a live thread" do
      allow(monitor).to receive(:collect_and_send_stats)
      monitor.start
      first_thread = monitor.instance_variable_get(:@thread)

      # Call start again while thread is alive — must be a no-op
      result = monitor.start
      expect(result).to be_nil
      expect(monitor.instance_variable_get(:@thread)).to equal(first_thread)

      monitor.stop
    end

    it "restarts after a dead thread (post-fork scenario)" do
      allow(monitor).to receive(:collect_and_send_stats)
      monitor.start

      # Simulate fork: @running=true but thread is dead
      monitor.instance_variable_get(:@thread).kill.join
      expect(monitor.instance_variable_get(:@thread).alive?).to be false

      # start must detect dead thread and spawn a new one
      new_thread = monitor.start
      expect(new_thread).to be_a(Thread)
      expect(new_thread.alive?).to be true

      monitor.stop
    end

    it "starts even when monitor_enabled is false" do
      DeadBro.configuration.monitor_enabled = false
      allow(monitor).to receive(:collect_and_send_stats)

      thread = monitor.start
      expect(thread).to be_a(Thread)
      expect(monitor.instance_variable_get(:@running)).to be true

      monitor.stop
    end

    it "does not start if enabled is false" do
      DeadBro.configuration.enabled = false
      expect(monitor.start).to be_nil
      expect(monitor.instance_variable_get(:@running)).to be false
    end

    it "starts a background thread when enabled" do
      allow(client).to receive(:post_monitor_stats)
      allow(monitor).to receive(:collect_and_send_stats)

      thread = monitor.start
      expect(thread).to be_a(Thread)
      expect(monitor.instance_variable_get(:@running)).to be true

      monitor.stop
    end

    it "sends a synchronous heartbeat on startup to fetch remote settings" do
      allow(monitor).to receive(:collect_and_send_stats)
      expect(client).to receive(:post_heartbeat).with(sync: true)

      monitor.start
      sleep(0.1)
      monitor.stop
    end

    # Collecting queries the job backend and the database, and saves samples
    # to Redis and /tmp: wasted when the client drops the result.
    it "doesn't collect stats the client wouldn't send" do
      asked = Queue.new
      answer_monitor_stats_wanted(client, false, asked)
      allow(monitor).to receive(:collect_and_send_stats)

      run_first_tick(monitor, asked)

      expect(monitor).not_to have_received(:collect_and_send_stats)
    end

    it "collects and sends stats the client would send" do
      asked = Queue.new
      answer_monitor_stats_wanted(client, true, asked)
      allow(monitor).to receive(:collect_and_send_stats)

      run_first_tick(monitor, asked)

      expect(monitor).to have_received(:collect_and_send_stats)
    end

    # assets:precompile in a Docker build without credentials: with eager_load
    # off, the SolidQueue query of the first tick loaded ActiveRecord before
    # the app had finished booting, and Rails warned about it.
    it "doesn't query the job backend without an API key" do
      DeadBro.configuration.api_key = nil
      keyless_client = DeadBro::Client.new(DeadBro.configuration)
      asked = Queue.new
      allow(keyless_client).to receive(:monitor_stats_wanted?).and_wrap_original do |original|
        original.call.tap { asked << true }
      end
      allow(DeadBro::Collectors::Jobs).to receive(:collect)

      run_first_tick(described_class.new(client: keyless_client), asked)

      expect(DeadBro::Collectors::Jobs).not_to have_received(:collect)
    end

    it "handles errors gracefully in the thread" do
      allow(monitor).to receive(:collect_and_send_stats).and_raise(StandardError.new("Test error"))
      allow(monitor).to receive(:log_error)

      monitor.start
      sleep(0.1) # Give thread time to run

      expect(monitor.instance_variable_get(:@running)).to be true
      expect(monitor).to have_received(:log_error).with(/Error collecting stats/)

      monitor.stop
    end
  end

  # The gem counts the payloads it drops; the monitor is what tells DeadBro.
  describe "reporting dropped payloads" do
    # The counts the client gives at each tick; the last one repeats.
    def drops_per_tick(client, *counts)
      allow(client).to receive(:dropped_payloads).and_return(*counts)
    end

    def tick(monitor)
      monitor.send(:report_dropped_payloads)
    end

    # A report as post_heartbeat gets it: its id and the counts.
    def report(counts)
      {report_id: a_kind_of(String), **counts}
    end

    # What post_heartbeat answers at each tick (the last one repeats). Returns
    # the reports it's given.
    def answer_reports(client, *answers)
      reports = []
      allow(client).to receive(:post_heartbeat) do |dropped_payloads:, **|
        reports << dropped_payloads
        (answers.size > 1) ? answers.shift : answers.first
      end
      reports
    end

    it "sends no heartbeat while nothing was dropped" do
      tick(monitor)

      expect(client).not_to have_received(:post_heartbeat)
    end

    it "sends the drops of each cause with a heartbeat, from its own thread" do
      drops_per_tick(client, {queue_full: 37, unserializable: 2, stuck_upload: 1})

      tick(monitor)

      expect(client).to have_received(:post_heartbeat)
        .with(sync: true, dropped_payloads: report(queue_full: 37, unserializable: 2, stuck_upload: 1))
    end

    it "leaves out the causes with nothing new" do
      drops_per_tick(client, no_drops.merge(queue_full: 5))

      tick(monitor)

      expect(client).to have_received(:post_heartbeat).with(sync: true, dropped_payloads: report(queue_full: 5))
    end

    it "sends only what was dropped since the report DeadBro took" do
      allow(client).to receive(:post_heartbeat).and_return(true)
      drops_per_tick(client, no_drops.merge(queue_full: 5), no_drops.merge(queue_full: 12, unserializable: 1))

      tick(monitor)
      tick(monitor)

      expect(client).to have_received(:post_heartbeat)
        .with(sync: true, dropped_payloads: report(queue_full: 7, unserializable: 1))
    end

    it "sends nothing more once everything is reported" do
      allow(client).to receive(:post_heartbeat).and_return(true)
      drops_per_tick(client, no_drops.merge(queue_full: 5))

      tick(monitor)
      tick(monitor)

      expect(client).to have_received(:post_heartbeat).once
    end

    # post_heartbeat answers nil near the open-file limit, and false when
    # DeadBro is unreachable, refuses the heartbeat or answers too late. It has
    # counted the report in the last case, and it counts an id once.
    it "sends a report DeadBro didn't answer again as it was, and later drops with the next one" do
      reports = answer_reports(client, false, nil, true)
      drops_per_tick(client, no_drops.merge(queue_full: 5), no_drops.merge(queue_full: 9))

      4.times { tick(monitor) }

      first, second, third, later = reports
      expect(first).to match(report(queue_full: 5))
      expect([second, third]).to all(eq(first))
      expect(later).to match(report(queue_full: 4))
      expect(later[:report_id]).not_to eq(first[:report_id])
    end

    it "reports on every tick, whether or not the monitor's stats are on" do
      asked = Queue.new
      answer_monitor_stats_wanted(client, false, asked)
      drops_per_tick(client, no_drops.merge(queue_full: 3))

      run_first_tick(monitor, asked)

      expect(client).to have_received(:post_heartbeat).with(sync: true, dropped_payloads: report(queue_full: 3))
    end

    it "keeps the thread running when reporting fails" do
      asked = Queue.new
      answer_monitor_stats_wanted(client, false, asked)
      allow(client).to receive(:dropped_payloads).and_raise(StandardError.new("Test error"))
      allow(monitor).to receive(:log_error)

      run_first_tick(monitor, asked)

      expect(monitor).to have_received(:log_error).with(/Error reporting dropped payloads/)
    end
  end

  # Threads don't survive a fork: a preloaded Puma worker has the parent's
  # monitor object, marked as running, and no thread.
  describe "#restart_after_fork" do
    def leave_thread_in_parent(monitor)
      monitor.instance_variable_set(:@running, true)
      monitor.instance_variable_set(:@thread, Thread.new {}.tap(&:join))
    end

    it "starts the thread again" do
      leave_thread_in_parent(monitor)

      monitor.restart_after_fork

      expect(monitor.instance_variable_get(:@thread)).to be_alive
    end

    # The settings came over with the fork, and a process forked for a single
    # job is gone within the interval.
    it "sends nothing before its first tick, an interval later" do
      asked = Queue.new
      answer_monitor_stats_wanted(client, true, asked)
      leave_thread_in_parent(monitor)

      monitor.restart_after_fork
      sleep(0.1)
      monitor.stop

      expect(asked).to be_empty
      expect(client).not_to have_received(:post_heartbeat)
    end

    it "ticks once the interval has passed" do
      stub_const("DeadBro::Monitor::SLEEP_INTERVAL_SECONDS", 0.05)
      asked = Queue.new
      answer_monitor_stats_wanted(client, false, asked)
      leave_thread_in_parent(monitor)

      monitor.restart_after_fork

      expect(Timeout.timeout(2) { asked.pop }).to be(true)
    end

    # Tracking can be turned on again in the app's settings, and nothing else
    # starts the thread in a forked process.
    it "starts the thread while tracking is off" do
      DeadBro.configuration.enabled = false
      leave_thread_in_parent(monitor)

      monitor.restart_after_fork

      expect(monitor.instance_variable_get(:@thread)).to be_alive
    end

    it "leaves what the parent had dropped for the parent to report" do
      allow(client).to receive(:dropped_payloads).and_return(no_drops.merge(queue_full: 40))
      leave_thread_in_parent(monitor)

      monitor.restart_after_fork
      monitor.stop
      monitor.send(:report_dropped_payloads)

      expect(client).not_to have_received(:post_heartbeat).with(hash_including(:dropped_payloads))
    end

    it "leaves a report the parent got no answer to for the parent to send again" do
      allow(client).to receive(:post_heartbeat).and_return(false)
      allow(client).to receive(:dropped_payloads).and_return(no_drops.merge(queue_full: 40))
      monitor.send(:report_dropped_payloads)
      leave_thread_in_parent(monitor)

      monitor.restart_after_fork
      monitor.stop
      monitor.send(:report_dropped_payloads)

      expect(client).to have_received(:post_heartbeat).once
    end

    it "doesn't raise when the thread can't be created" do
      leave_thread_in_parent(monitor)
      allow(Thread).to receive(:new).and_raise(ThreadError, "can't create Thread")
      allow(monitor).to receive(:log_error)

      expect { monitor.restart_after_fork }.not_to raise_error
      expect(monitor).to have_received(:log_error).with(/Error restarting after a fork/)
    end

    it "leaves a live thread alone" do
      thread = monitor.start

      monitor.restart_after_fork

      expect(monitor.instance_variable_get(:@thread)).to equal(thread)
    end

    it "doesn't start a monitor that was stopped" do
      monitor.start
      monitor.stop

      monitor.restart_after_fork

      expect(monitor.instance_variable_get(:@thread)).to be_nil
    end

    it "doesn't start a monitor that never ran" do
      monitor.restart_after_fork

      expect(monitor.instance_variable_get(:@thread)).to be_nil
    end
  end

  describe "#stop" do
    it "stops the running thread" do
      allow(client).to receive(:post_monitor_stats)
      allow(monitor).to receive(:collect_and_send_stats)

      monitor.start
      expect(monitor.instance_variable_get(:@running)).to be true

      monitor.stop
      expect(monitor.instance_variable_get(:@running)).to be false
      expect(monitor.instance_variable_get(:@thread)).to be_nil
    end

    it "handles stop when not running" do
      expect { monitor.stop }.not_to raise_error
    end
  end

  describe "#log_error" do
    it "logs to Rails logger when available" do
      rails_logger = double("Rails.logger")
      if defined?(Rails)
        allow(Rails).to receive(:logger).and_return(rails_logger)
      else
        stub_const("Rails", double(logger: rails_logger))
      end
      allow(rails_logger).to receive(:error)

      monitor.send(:log_error, "Test error")

      expect(rails_logger).to have_received(:error).with("[DeadBro::Monitor] Test error")
    end

    it "logs to stderr when Rails is not available" do
      # Temporarily hide Rails
      rails_defined = defined?(Rails)
      rails_module = Rails if rails_defined
      Object.send(:remove_const, :Rails) if rails_defined

      expect {
        monitor.send(:log_error, "Test error")
      }.to output("[DeadBro::Monitor] Test error\n").to_stderr

      # Restore Rails
      stub_const("Rails", rails_module) if rails_defined && !defined?(Rails)
    end
  end

  describe "integration with client" do
    it "calls post_monitor_stats with collected stats" do
      fake_jobs_payload = {queue_system: :sidekiq}
      fake_network_payload = {available: true}

      allow(DeadBro::Collectors::Jobs).to receive(:collect).and_return(fake_jobs_payload)
      allow(DeadBro::Collectors::Network).to receive(:collect).and_return(fake_network_payload)

      # Stub optional collectors if they are called (depending on default config)
      # Assuming default config might fail if not stubbed, or we can explicity enable them
      allow(DeadBro.configuration).to receive(:enable_db_stats).and_return(true)
      allow(DeadBro.configuration).to receive(:enable_process_stats).and_return(true)
      allow(DeadBro.configuration).to receive(:enable_system_stats).and_return(true)

      allow(DeadBro::Collectors::Database).to receive(:collect).and_return({db: "stats"})
      allow(DeadBro::Collectors::ProcessInfo).to receive(:collect).and_return({process: "stats"})
      allow(DeadBro::Collectors::System).to receive(:collect).and_return({system: "stats"})

      expect(client).to receive(:post_monitor_stats).with(hash_including(
        :environment,
        :host,
        :pid,
        :current_time,
        :jobs,
        :network,
        :db,
        :process,
        :system
      ))

      monitor.send(:collect_and_send_stats)
    end
  end
end
