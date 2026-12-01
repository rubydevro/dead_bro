# frozen_string_literal: true

require "io/wait"
require "tempfile"
require "timeout"
require "spec_helper"

RSpec.describe "Guards around DeadBro's uploads" do
  let(:config) do
    DeadBro::Configuration.new.tap do |c|
      c.enabled = true
      c.api_key = "test_key"
      c.sample_rate = 100
      c.open_timeout = 0.05
      c.read_timeout = 0.05
    end
  end
  let(:client) { DeadBro::Client.new(config) }
  let(:http) { double("Net::HTTP", "use_ssl=": nil, "open_timeout=": nil, "read_timeout=": nil) }

  before do
    allow(Net::HTTP).to receive(:new).and_return(http)
    DeadBro::FdPressure.reset!
  end

  describe "the upload deadline" do
    before { stub_const("DeadBro::Client::UPLOAD_DEADLINE_PADDING_SECONDS", 0.2) }

    # What Net::BufferedIO#rbuf_fill does once the socket's fd number belongs
    # to a regular file: OpenSSL asks to wait for more data, and waiting on a
    # file returns at once, so read_timeout never fires.
    it "stops an upload stuck waiting on an fd that is always readable" do
      file = Tempfile.new("proc_status")
      allow(http).to receive(:request) { loop { file.to_io.wait_readable(config.read_timeout) } }

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Timeout.timeout(5) { client.post_metric(event_name: "test", payload: {}) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(elapsed).to be < 1.0
    ensure
      file&.close!
    end

    it "counts a stopped upload as a failure for the circuit breaker" do
      allow(http).to receive(:request) { sleep }
      breaker = client.instance_variable_get(:@circuit_breaker)

      expect { client.post_metric(event_name: "test", payload: {}) }
        .to change { breaker.instance_variable_get(:@failure_count) }.by(1)
    end

    it "leaves an upload that finishes in time alone" do
      allow(http).to receive(:request) { sleep 0.05; Net::HTTPOK.new("1.1", "200", "OK") }

      expect(client.post_metric(event_name: "test", payload: {})).to be_nil
      expect(http).to have_received(:request).once
    end

    it "is the connect and read timeouts plus the padding" do
      expect(client.send(:upload_deadline_seconds)).to be_within(0.001).of(0.3)
    end
  end

  describe "near the open-file limit" do
    it "skips metric, monitor and heartbeat uploads" do
      allow(DeadBro::FdPressure).to receive(:high?).and_return(true)
      allow(http).to receive(:request)
      config.monitor_enabled = true

      client.post_metric(event_name: "test", payload: {})
      client.post_monitor_stats({})
      client.post_heartbeat
      client.post_heartbeat(sync: true)

      expect(http).not_to have_received(:request)
    end

    it "uploads as usual below it" do
      allow(DeadBro::FdPressure).to receive(:high?).and_return(false)
      allow(http).to receive(:request)

      client.post_metric(event_name: "test", payload: {})

      expect(http).to have_received(:request).once
    end
  end
end

RSpec.describe DeadBro::FdPressure do
  before { described_class.reset! }
  after { described_class.reset! }

  it "is low when the process has few files open" do
    allow(Process).to receive(:getrlimit).with(:NOFILE).and_return([1_000_000, 1_000_000])

    expect(described_class.high?).to be(false)
  end

  it "is high at 90% of the soft limit" do
    open_now = described_class.open_fd_count
    allow(Process).to receive(:getrlimit).with(:NOFILE).and_return([(open_now / 0.9).floor, 1_000_000])

    expect(described_class.high?).to be(true)
  end

  it "is high when listing open files fails because none are left" do
    allow(Dir).to receive(:children).and_raise(Errno::EMFILE)

    expect(described_class.high?).to be(true)
  end

  it "is low when the limit can't be read" do
    allow(Process).to receive(:getrlimit).and_raise(NotImplementedError)

    expect(described_class.high?).to be(false)
  end

  it "caches its answer for a moment" do
    allow(Process).to receive(:getrlimit).with(:NOFILE).and_return([1_000_000, 1_000_000])
    described_class.high?
    described_class.high?

    expect(Process).to have_received(:getrlimit).once
  end
end

RSpec.describe DeadBro::Dispatcher, "stuck worker watchdog" do
  around do |example|
    DeadBro::Dispatcher.inline = false
    example.run
  ensure
    DeadBro::Dispatcher.inline = true
  end

  before { stub_const("DeadBro::Dispatcher::STUCK_JOB_SECONDS", 0.2) }

  let(:dispatcher) { described_class.new(workers: 1) }

  after { dispatcher.shutdown }

  it "replaces a worker stuck on one job, so later jobs still run" do
    dispatcher.dispatch { sleep }
    sleep 0.3

    ran = Queue.new
    dispatcher.dispatch { ran << :ok }

    expect(Timeout.timeout(2) { ran.pop }).to eq(:ok)
    expect(dispatcher.stuck_count).to eq(1)
  end

  it "leaves a worker that is busy on a short job alone" do
    ran = Queue.new
    dispatcher.dispatch { sleep 0.05; ran << :first }
    dispatcher.dispatch { ran << :second }

    expect(Timeout.timeout(2) { [ran.pop, ran.pop] }).to eq([:first, :second])
    expect(dispatcher.stuck_count).to eq(0)
  end

  it "leaves an idle worker alone however long it waits" do
    sleep 0.3
    ran = Queue.new
    dispatcher.dispatch { ran << :ok }

    expect(Timeout.timeout(2) { ran.pop }).to eq(:ok)
    expect(dispatcher.stuck_count).to eq(0)
  end
end
