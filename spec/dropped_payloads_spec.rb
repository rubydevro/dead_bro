# frozen_string_literal: true

require "json"
require "timeout"
require "spec_helper"

# What the gem drops before it reaches DeadBro is counted in the dispatcher
# and the client, and the monitor reports the counts with a heartbeat.
RSpec.describe "Dropped payloads" do
  describe DeadBro::Dispatcher do
    around do |example|
      DeadBro::Dispatcher.inline = false
      example.run
    ensure
      DeadBro::Dispatcher.inline = true
    end

    it "counts the jobs it drops while its queue is full" do
      dispatcher = described_class.new(queue_size: 2, workers: 1)
      release = Queue.new
      started = Queue.new

      dispatcher.dispatch do
        started << true
        release.pop
      end
      Timeout.timeout(2) { started.pop } # the worker is busy; the queue is empty
      accepted = Array.new(5) { dispatcher.dispatch {} }

      expect(accepted).to eq([true, true, false, false, false])
      expect(dispatcher.dropped_count).to eq(3)
    ensure
      release << true
      dispatcher.shutdown
    end

    describe "the process's counts" do
      around do |example|
        pool = described_class.instance_variable_get(:@instance)
        example.run
      ensure
        described_class.instance_variable_set(:@instance, pool)
      end

      it "are zero, without booting a pool, in a process that dispatched nothing" do
        described_class.instance_variable_set(:@instance, nil)

        expect(described_class.dropped_count).to eq(0)
        expect(described_class.stuck_count).to eq(0)
        expect(described_class.instance_variable_get(:@instance)).to be_nil
      end

      it "are the pool's" do
        pool = instance_double(described_class, dropped_count: 12, stuck_count: 1)
        described_class.instance_variable_set(:@instance, pool)

        expect(described_class.dropped_count).to eq(12)
        expect(described_class.stuck_count).to eq(1)
      end
    end
  end

  describe DeadBro::Client do
    let(:config) do
      DeadBro::Configuration.new.tap do |c|
        c.enabled = true
        c.api_key = "test_key"
      end
    end
    let(:client) { described_class.new(config) }
    let(:http) { double("Net::HTTP", "use_ssl=": nil, "open_timeout=": nil, "read_timeout=": nil) }
    let(:bodies) { [] }

    before do
      allow(Net::HTTP).to receive(:new).and_return(http)
      allow(http).to receive(:request) do |request|
        bodies << JSON.parse(request.body)
        response
      end
      DeadBro::FdPressure.reset!
    end

    let(:response) { Net::HTTPAccepted.new("1.1", "202", "Accepted").tap { |r| stub_body(r, "{}") } }

    def stub_body(response, body)
      response.instance_variable_set(:@read, true)
      response.instance_variable_set(:@body, body)
    end

    describe "#dropped_payloads" do
      it "gives the process's counts by cause" do
        allow(DeadBro::Dispatcher).to receive_messages(dropped_count: 37, stuck_count: 1)
        unserializable = Object.new
        def unserializable.to_json(*)
          raise NoMethodError, "undefined method for #<Tempfile>"
        end
        2.times { client.post_metric(event_name: "test", payload: {upload: unserializable}) }

        expect(client.dropped_payloads).to eq(queue_full: 37, unserializable: 2, stuck_upload: 1)
      end
    end

    describe "#post_heartbeat with dropped payloads" do
      it "sends them in the heartbeat's payload, without the dispatcher" do
        expect(DeadBro::Dispatcher).not_to receive(:instance)

        client.post_heartbeat(sync: true, dropped_payloads: {report_id: "c3b1f0de-7a52", queue_full: 37, stuck_upload: 1})

        expect(bodies.size).to eq(1)
        expect(bodies.first["event"]).to eq("heartbeat")
        expect(bodies.first["payload"])
          .to include("dropped_payloads" => {"report_id" => "c3b1f0de-7a52", "queue_full" => 37, "stuck_upload" => 1})
      end

      it "answers true once DeadBro has taken the heartbeat" do
        expect(client.post_heartbeat(sync: true, dropped_payloads: {queue_full: 1})).to be(true)
      end

      context "when DeadBro refuses the heartbeat" do
        let(:response) { Net::HTTPInsufficientStorage.new("1.1", "507", "Insufficient Storage").tap { |r| stub_body(r, "{}") } }

        it "answers false" do
          expect(client.post_heartbeat(sync: true, dropped_payloads: {queue_full: 1})).to be(false)
        end
      end

      it "answers false when DeadBro can't be reached" do
        allow(http).to receive(:request).and_raise(Errno::ECONNREFUSED)

        expect(client.post_heartbeat(sync: true, dropped_payloads: {queue_full: 1})).to be(false)
      end

      it "sends nothing near the open-file limit" do
        allow(DeadBro::FdPressure).to receive(:high?).and_return(true)

        expect(client.post_heartbeat(sync: true, dropped_payloads: {queue_full: 1})).to be_falsey
        expect(bodies).to be_empty
      end

      it "leaves a heartbeat without drops as it was" do
        client.post_heartbeat(sync: true)

        expect(bodies.first["payload"].keys).to eq(["rails_env"])
      end
    end
  end

  # A preloaded Puma or Unicorn worker: the monitor thread stays in the
  # parent, and starts again when the worker first sends or drops something.
  describe "in a forked process", if: Process.respond_to?(:fork) do
    let(:client) do
      instance_double(DeadBro::Client, post_heartbeat: true, monitor_stats_wanted?: false,
        dropped_payloads: {queue_full: 0, unserializable: 0, stuck_upload: 0})
    end
    let(:monitor) { DeadBro::Monitor.new(client: client) }

    before do
      DeadBro.reset_configuration!
      DeadBro.configuration.enabled = true
      @monitor_before = DeadBro.monitor
      @pool_before = DeadBro::Dispatcher.instance_variable_get(:@instance)
      DeadBro.monitor = monitor
      monitor.start
    end

    after do
      monitor.stop
      DeadBro.monitor = @monitor_before
      DeadBro::Dispatcher.instance_variable_set(:@instance, @pool_before)
      DeadBro.reset_configuration!
    end

    # Runs the block in a forked process and returns what it wrote back.
    def in_fork
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        writer.write(yield.to_s)
        writer.close
        exit!(0) # leave the parent's at_exit hooks (RSpec, SimpleCov) alone
      end
      writer.close
      Timeout.timeout(10) { reader.read }
    ensure
      Process.wait(pid) if pid
      reader&.close
    end

    def monitor_thread_alive?
      DeadBro.monitor.instance_variable_get(:@thread)&.alive? ? "alive" : "dead"
    end

    def first_dispatch
      DeadBro::Dispatcher.inline = false
      done = Queue.new
      DeadBro::Dispatcher.instance.dispatch { done << true }
      Timeout.timeout(2) { done.pop }
    end

    it "has no monitor thread until it dispatches something" do
      expect(in_fork { monitor_thread_alive? }).to eq("dead")
    end

    it "starts the monitor again when the parent's pool is rebuilt" do
      DeadBro::Dispatcher.instance_variable_set(:@instance, DeadBro::Dispatcher.new(workers: 1))

      state = in_fork do
        first_dispatch
        monitor_thread_alive?
      end

      expect(state).to eq("alive")
    end

    it "starts the monitor again when the pool is first built there" do
      DeadBro::Dispatcher.instance_variable_set(:@instance, nil)

      state = in_fork do
        first_dispatch
        monitor_thread_alive?
      end

      expect(state).to eq("alive")
    end

    # It never reaches the dispatcher, so the process may not dispatch anything.
    context "when it can't serialize its first payloads" do
      let(:client) do
        DeadBro.configuration.api_key = "test_key"
        DeadBro::Client.new(DeadBro.configuration).tap { |client| allow(client).to receive(:post_heartbeat) }
      end

      def drop_unserializable
        unserializable = Object.new
        def unserializable.to_json(*)
          raise NoMethodError, "undefined method for #<Tempfile>"
        end
        client.post_metric(event_name: "test", payload: {upload: unserializable})
      end

      it "starts the monitor again and reports them, without the parent's" do
        2.times { drop_unserializable }

        state = in_fork do
          3.times { drop_unserializable }
          "#{monitor_thread_alive?}, #{monitor.send(:build_report)&.dig(:payload, :unserializable).inspect} to report"
        end

        expect(state).to eq("alive, 3 to report")
      end
    end
  end
end
