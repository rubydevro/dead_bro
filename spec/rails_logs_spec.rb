# frozen_string_literal: true

require "spec_helper"
require "logger"
require "stringio"
require "active_support/logger"
require "active_support/tagged_logging"
require "active_support/broadcast_logger"
require "dead_bro/sql_tracking_middleware"
require "dead_bro/job_sql_tracking_middleware"

# With the app's rails_logs_enabled setting on, the lines the app writes
# through Rails.logger while a tracked request or job runs are sent with its
# sample, like the lines written through DeadBro.logger. Until the setting is
# on, Rails.logger is not touched.
RSpec.describe DeadBro::RailsLogs do
  let(:config) { DeadBro.configuration }
  let(:output) { StringIO.new }
  let(:rails_logger) { ActiveSupport::BroadcastLogger.new(ActiveSupport::Logger.new(output)) }
  # What Client#post_metric got, with the log lines as they were at that
  # moment: the real client hands the payload to a worker there.
  let(:posted) { [] }
  let(:client) do
    instance_double(DeadBro::Client).tap do |double|
      allow(double).to receive(:post_metric) do |**kwargs|
        payload = kwargs[:payload]
        # A request's payload is built on a dispatcher worker (RequestCapture#to_payload).
        payload = payload.to_payload if payload.respond_to?(:to_payload)
        posted << payload.merge(logs: payload[:logs].map(&:dup))
      end
      allow(double).to receive(:post_heartbeat)
    end
  end

  def events
    [DeadBro::Subscriber::EVENT_NAME, "start_processing.action_controller", "perform_start.active_job",
      DeadBro::JobSubscriber::JOB_EVENT_NAME, DeadBro::SqlSubscriber::SQL_EVENT_NAME]
  end

  def reset_thread
    [described_class::ACTIVE_KEY, DeadBro::SuperSample::REQUEST_KEY, DeadBro::SuperSample::JOB_KEY,
      DeadBro::SpanTracker::THREAD_KEY, DeadBro::SqlSubscriber::THREAD_LOCAL_KEY,
      DeadBro::SqlSubscriber::THREAD_LOCAL_AGGREGATES_KEY, DeadBro::SqlSubscriber::THREAD_LOCAL_CALL_COUNTS_KEY,
      DeadBro::SqlSubscriber::THREAD_LOCAL_TXN_EVENTS_KEY, DeadBro::LightweightMemoryTracker::THREAD_LOCAL_KEY,
      DeadBro::GcTracker::THREAD_KEY, DeadBro::ArObjectTracker::THREAD_KEY,
      DeadBro::JobSubscriber::JOB_DECISION_KEY, DeadBro::SqlTrackingMiddleware::TRACKED_KEY,
      DeadBro::TRACKING_START_TIME_KEY].each { |key| Thread.current[key] = nil }
    DeadBro.logger.clear
  end

  before do
    DeadBro.reset_configuration!
    config.enabled = true
    config.sample_rate = 100
    config.rails_logs_enabled = true
    events.each { |event| ActiveSupport::Notifications.unsubscribe(event) }
    reset_thread
    stub_const("Rails", double("Rails", logger: rails_logger, cache: nil))
    DeadBro::Subscriber.subscribe!(client: client)
    DeadBro::JobSqlTrackingMiddleware.subscribe!
    DeadBro::JobSubscriber.subscribe!(client: client)
    DeadBro::SpanTracker.subscribe!
  end

  after do
    events.each { |event| ActiveSupport::Notifications.unsubscribe(event) }
    reset_thread
  end

  # What Rails' router does for one action. `after_action` runs once the
  # process_action listeners have: that is when Rails logs "Completed 200 OK".
  def router(after_action: nil, &body)
    lambda do |_env|
      payload = {controller: "OrdersController", action: "show", format: "html", method: "GET", path: "/orders/7", status: 200}
      ActiveSupport::Notifications.instrument("start_processing.action_controller", payload)
      ActiveSupport::Notifications.instrument(DeadBro::Subscriber::EVENT_NAME, payload) { body&.call }
      after_action&.call
      [200, {}, ["ok"]]
    end
  end

  # One request through DeadBro's middleware. Returns the lines sent with it
  # as [severity, message] pairs.
  def lines_of_request(app = nil, &body)
    sent = posted.size
    (app || DeadBro::SqlTrackingMiddleware.new(router(&body))).call({})
    posted[sent]&.fetch(:logs)&.map { |line| [line[:sev], line[:msg]] }
  end

  def job
    stub_const("InvoiceExportJob", Class.new do
      def arguments
        []
      end

      def job_id
        "8c1f4e2a"
      end

      def queue_name
        "default"
      end

      def enqueued_at
      end
    end)
    InvoiceExportJob.new
  end

  # What Active Job does for one job. Returns the lines sent with it.
  def lines_of_job(job, &body)
    sent = posted.size
    ActiveSupport::Notifications.instrument("perform_start.active_job", job: job)
    ActiveSupport::Notifications.instrument(DeadBro::JobSubscriber::JOB_EVENT_NAME, job: job) { body&.call }
    posted[sent]&.fetch(:logs)&.map { |line| [line[:sev], line[:msg]] }
  end

  def written
    output.string.lines.map(&:chomp)
  end

  describe "while the setting is off" do
    before { config.rails_logs_enabled = false }

    it "leaves Rails.logger as the app built it and sends none of its lines" do
      lines = lines_of_request do
        Rails.logger.info("Order 7 loaded")
        DeadBro.logger.info("Charging the card")
      end

      expect(rails_logger.singleton_class.ancestors).not_to include(described_class::Hook)
      expect(lines).to eq([["info", "Charging the card"]])
      expect(written).to include("Order 7 loaded")
    end

    it "is off until the dashboard turns it on" do
      DeadBro.reset_configuration!

      expect(DeadBro.configuration.rails_logs_enabled).to be false

      DeadBro.configuration.apply_remote_settings("rails_logs_enabled" => true)
      expect(DeadBro.configuration.rails_logs_enabled).to be true

      DeadBro.configuration.apply_remote_settings("rails_logs_enabled" => false)
      expect(DeadBro.configuration.rails_logs_enabled).to be false
    end

    it "stops recording on a logger that has the hook once the setting is turned off again" do
      config.rails_logs_enabled = true
      lines_of_request { Rails.logger.info("Order 7 loaded") }
      config.rails_logs_enabled = false

      expect(lines_of_request { Rails.logger.info("Order 8 loaded") }).to eq([])
      expect(written).to eq(["Order 7 loaded", "Order 8 loaded"])
    end
  end

  describe "a request" do
    it "comes with the lines the app logged, in order, with their severity" do
      lines = lines_of_request do
        Rails.logger.debug("Order Load (0.4ms)")
        Rails.logger.info("Order 7 loaded")
        Rails.logger.warn("Stock is low")
        Rails.logger.error("Card declined")
        Rails.logger.fatal("Payment gateway unreachable")
        Rails.logger.unknown("Shutting down")
      end

      expect(lines).to eq([
        ["debug", "Order Load (0.4ms)"],
        ["info", "Order 7 loaded"],
        ["warn", "Stock is low"],
        ["error", "Card declined"],
        ["fatal", "Payment gateway unreachable"],
        ["unknown", "Shutting down"]
      ])
    end

    it "still writes every line to the app's own log, once" do
      lines_of_request do
        Rails.logger.info("Order 7 loaded")
        Rails.logger.add(Logger::WARN, "Stock is low")
        Rails.logger.log(Logger::ERROR) { "Card declined" }
      end

      expect(written).to eq(["Order 7 loaded", "Stock is low", "Card declined"])
    end

    it "records a line given as a block, running the block once" do
      runs = 0

      lines = lines_of_request do
        Rails.logger.info do
          runs += 1
          "Order 7 loaded"
        end
      end

      expect(runs).to eq(1)
      expect(lines).to eq([["info", "Order 7 loaded"]])
      expect(written).to eq(["Order 7 loaded"])
    end

    it "records the lines written with #add and #log" do
      lines = lines_of_request do
        Rails.logger.add(Logger::WARN, "Stock is low")
        Rails.logger.add(Logger::INFO, nil, "Order 7 loaded")
        Rails.logger.log(Logger::ERROR) { "Card declined" }
        Rails.logger.add(nil, "Shutting down")
      end

      expect(lines).to eq([["warn", "Stock is low"], ["info", "Order 7 loaded"], ["error", "Card declined"], ["unknown", "Shutting down"]])
    end

    it "skips a line under the logger's level, without running its block" do
      rails_logger.level = Logger::INFO
      runs = 0

      lines = lines_of_request do
        Rails.logger.debug { runs += 1 }
        Rails.logger.debug("Order Load (0.4ms)")
        Rails.logger.info("Order 7 loaded")
      end

      expect(runs).to eq(0)
      expect(lines).to eq([["info", "Order 7 loaded"]])
    end

    it "skips the lines the app silences" do
      lines = lines_of_request do
        Rails.logger.silence(Logger::ERROR) do
          Rails.logger.info("Order 7 loaded")
          Rails.logger.error("Card declined")
        end
      end

      expect(lines).to eq([["error", "Card declined"]])
      expect(written).to eq(["Card declined"])
    end

    it "records a line logged while another line's block runs, ahead of it" do
      lines = lines_of_request do
        Rails.logger.info do
          Rails.logger.debug("Order Load (0.4ms)")
          "Order 7 loaded"
        end
      end

      expect(lines).to eq([["debug", "Order Load (0.4ms)"], ["info", "Order 7 loaded"]])
    end

    it "drops the colors Rails gives its lines in development" do
      lines = lines_of_request { Rails.logger.debug("  \e[1m\e[36mOrder Load (0.4ms)\e[0m  \e[1m\e[34mSELECT 1\e[0m") }

      expect(lines).to eq([["debug", "  Order Load (0.4ms)  SELECT 1"]])
      expect(written.first).to include("\e[1m")
    end

    it "cuts a long line and skips an empty one" do
      lines = lines_of_request do
        Rails.logger.info("a" * 1500)
        Rails.logger.info("")
        Rails.logger.info("  ")
        Rails.logger.info(nil)
      end

      expect(lines).to eq([["info", "#{"a" * 1000}…"]])
    end

    it "keeps a line readable when it holds bytes that aren't valid UTF-8" do
      lines = lines_of_request { Rails.logger.info("caf\xE9 \x00order".b) }

      expect(lines.first.last).to eq("caf� order")
    end

    it "records an exception by its message and class, and plain data as Ruby shows it" do
      lines = lines_of_request do
        Rails.logger.error(ArgumentError.new("amount is negative"))
        Rails.logger.info({event: "paid", order_id: 7})
        Rails.logger.info(:paid)
      end

      expect(lines).to eq([
        ["error", "amount is negative (ArgumentError)"],
        ["info", {event: "paid", order_id: 7}.inspect],
        ["info", ":paid"]
      ])
    end

    it "names any other object by its class, so the app's own code runs once" do
      stub_const("Shipment", Class.new do
        attr_reader :inspected

        def inspect
          @inspected = @inspected.to_i + 1
          "#<Shipment 12>"
        end
      end)
      shipment = Shipment.new

      lines = lines_of_request { Rails.logger.info(shipment) }

      expect(lines).to eq([["info", "#<Shipment>"]])
      expect(shipment.inspected).to eq(1)
      expect(written).to eq(["#<Shipment 12>"])
    end

    it "keeps a line written through DeadBro.logger once, not again as the echo in the app's log" do
      lines = lines_of_request do
        DeadBro.logger.info("Charging the card")
        Rails.logger.info("Order 7 loaded")
      end

      expect(lines).to eq([["info", "Charging the card"], ["info", "Order 7 loaded"]])
      expect(written.first).to match(/\A\[DeadBro\] .* INFO: Charging the card\z/)
    end

    it "sends the first max_logs_to_send lines" do
      config.max_logs_to_send = 2
      real_client = DeadBro::Client.new(config)

      lines_of_request { 3.times { |i| Rails.logger.info("Line #{i}") } }
      payload = real_client.send(:truncate_payload_for_request, posted.last)

      expect(payload[:logs].map { |line| line[:msg] }).to eq(["Line 0", "Line 1"])
      expect(payload[:logs_total_count]).to eq(3)
    end

    it "stops at the buffer's cap, like the lines written through DeadBro.logger" do
      lines = lines_of_request { (DeadBro::Logger::MAX_LOG_ENTRIES + 5).times { |i| Rails.logger.info("Line #{i}") } }

      expect(lines.size).to eq(DeadBro::Logger::MAX_LOG_ENTRIES + 1)
      expect(lines.last.last).to include("5 log entries dropped")
    end

    it "doesn't record what is logged before or after it" do
      Rails.logger.info("Booting")
      lines = lines_of_request { Rails.logger.info("Order 7 loaded") }
      Rails.logger.info("Idle")

      expect(lines).to eq([["info", "Order 7 loaded"]])
      expect(DeadBro.logger.logs.map { |line| line[:msg] }).to eq(["Order 7 loaded"])
      expect(Thread.current[described_class::ACTIVE_KEY]).to be_nil
    end

    it "doesn't record a request that isn't tracked" do
      config.enabled = false

      lines_of_request { Rails.logger.info("Order 7 loaded") }

      expect(posted).to be_empty
      expect(DeadBro.logger.logs).to eq([])
      expect(written).to eq(["Order 7 loaded"])
    end

    it "stops recording when the action raises" do
      app = DeadBro::SqlTrackingMiddleware.new(router { raise "card declined" })

      expect { app.call({}) }.to raise_error("card declined")
      expect(Thread.current[described_class::ACTIVE_KEY]).to be_nil
    end

    context "with the line Rails logs once the action has completed" do
      let(:completed) { -> { Rails.logger.info("Completed 200 OK in 12ms") } }

      it "comes with it when the payload is held for the middleware chain" do
        tracking = DeadBro::SqlTrackingMiddleware.new(router(after_action: completed) { Rails.logger.info("Order 7 loaded") })
        app = DeadBro::MiddlewareProbe.new(tracking, "DeadBro::SqlTrackingMiddleware", DeadBro::SpanTracker::MIDDLEWARE)

        expect(lines_of_request(app)).to eq([["info", "Order 7 loaded"], ["info", "Completed 200 OK in 12ms"]])
      end

      it "comes without it when the app's stack has no probes: the payload is sent as the action finishes" do
        app = DeadBro::SqlTrackingMiddleware.new(router(after_action: completed) { Rails.logger.info("Order 7 loaded") })

        expect(lines_of_request(app)).to eq([["info", "Order 7 loaded"]])
      end
    end
  end

  describe "a job" do
    it "comes with the lines it logged" do
      lines = lines_of_job(job) do
        Rails.logger.info("Exporting 3 invoices")
        Rails.logger.warn("Invoice 12 has no address")
      end

      expect(lines).to eq([["info", "Exporting 3 invoices"], ["warn", "Invoice 12 has no address"]])
      expect(Thread.current[described_class::ACTIVE_KEY]).to be_nil
    end

    it "leaves a tracked request recording when it runs inside one" do
      export = job

      lines_of_request do
        lines_of_job(export) { Rails.logger.info("Exporting 3 invoices") }
        Rails.logger.info("Export finished")
      end

      # The job's payload is sent first, then the request's.
      expect(posted.size).to eq(2)
      expect(posted.last[:logs].map { |line| line[:msg] }).to include("Export finished")
    end

    it "isn't recorded while the setting is off" do
      config.rails_logs_enabled = false

      expect(lines_of_job(job) { Rails.logger.info("Exporting 3 invoices") }).to eq([])
    end
  end

  describe "the app's logger" do
    it "is recorded once per line when it is a plain Logger, whose #info calls #add" do
      plain = Logger.new(output)
      plain.formatter = proc { |_severity, _time, _progname, message| "#{message}\n" }
      stub_const("Rails", double("Rails", logger: plain, cache: nil))

      lines = lines_of_request do
        Rails.logger.info("Order 7 loaded")
        Rails.logger.warn { "Stock is low" }
      end

      expect(lines).to eq([["info", "Order 7 loaded"], ["warn", "Stock is low"]])
      expect(written).to eq(["Order 7 loaded", "Stock is low"])
    end

    it "is recorded once per line when it broadcasts to several loggers" do
      second = StringIO.new
      rails_logger.broadcast_to(ActiveSupport::Logger.new(second))

      lines = lines_of_request { Rails.logger.info("Order 7 loaded") }

      expect(lines).to eq([["info", "Order 7 loaded"]])
      expect(second.string).to eq("Order 7 loaded\n")
    end

    context "when it is a tagged logger, as Rails builds it for production" do
      let(:rails_logger) do
        ActiveSupport::BroadcastLogger.new(ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(output)))
      end

      it "is recorded without the tags, which stay in the app's own log" do
        lines = lines_of_request do
          Rails.logger.tagged("checkout") { Rails.logger.info("Order 7 loaded") }
          Rails.logger.push_tags("billing")
          Rails.logger.warn("Card declined")
          Rails.logger.pop_tags
        end

        expect(lines).to eq([["info", "Order 7 loaded"], ["warn", "Card declined"]])
        expect(written).to eq(["[checkout] Order 7 loaded", "[billing] Card declined"])
      end

      # Without a block, a BroadcastLogger's #tagged answers with a logger of
      # its own: the line doesn't go through Rails.logger.
      it "isn't recorded for a line written through what #tagged returns without a block" do
        lines = lines_of_request { Rails.logger.tagged("checkout").info("Order 7 loaded") }

        expect(lines).to eq([])
        expect(written).to eq(["[checkout] Order 7 loaded"])
      end
    end

    it "gets the keyword arguments it was called with" do
      structured = Class.new(Logger) do
        attr_reader :data

        def info(message = nil, **data)
          (@data ||= []) << data
          super(message)
        end
      end.new(output)
      structured.formatter = proc { |_severity, _time, _progname, message| "#{message}\n" }
      stub_const("Rails", double("Rails", logger: structured, cache: nil))

      Rails.logger.info("Booting", pid: 41)
      lines = lines_of_request { Rails.logger.info("Order paid", order_id: 7) }
      Rails.logger.info("Idle", pid: 41)

      expect(structured.data).to eq([{pid: 41}, {order_id: 7}, {pid: 41}])
      expect(lines).to eq([["info", "Order paid"]])
      expect(written).to eq(["Booting", "Order paid", "Idle"])
    end

    it "is hooked again when the app replaces it" do
      lines_of_request { Rails.logger.info("Order 7 loaded") }
      replacement = ActiveSupport::Logger.new(output)
      stub_const("Rails", double("Rails", logger: replacement, cache: nil))

      expect(lines_of_request { Rails.logger.info("Order 8 loaded") }).to eq([["info", "Order 8 loaded"]])
    end

    it "is left alone when it isn't a Ruby Logger" do
      custom = Class.new do
        attr_reader :lines

        def info(message, payload = nil)
          (@lines ||= []) << [message, payload]
        end

        def level
          0
        end
      end.new
      stub_const("Rails", double("Rails", logger: custom, cache: nil))

      lines = lines_of_request { Rails.logger.info("Order paid", {order_id: 7}) }

      expect(custom.singleton_class.ancestors).not_to include(described_class::Hook)
      expect(lines).to eq([])
      expect(custom.lines).to eq([["Order paid", {order_id: 7}]])
    end

    it "is left alone when it is frozen" do
      frozen = Logger.new(output)
      frozen.formatter = proc { |_severity, _time, _progname, message| "#{message}\n" }
      stub_const("Rails", double("Rails", logger: frozen.freeze, cache: nil))

      expect(lines_of_request { Rails.logger.info("Order 7 loaded") }).to eq([])
      expect(written).to eq(["Order 7 loaded"])
    end

    it "still writes the line when recording it fails" do
      allow(DeadBro.logger).to receive(:capture).and_raise(NoMethodError, "undefined method")

      expect { lines_of_request { Rails.logger.info("Order 7 loaded") } }.not_to raise_error
      expect(written).to eq(["Order 7 loaded"])
    end

    it "raises the app's own error from a line's block, as it does without the hook" do
      app = DeadBro::SqlTrackingMiddleware.new(router { Rails.logger.info { raise KeyError, "order_id" } })

      expect { app.call({}) }.to raise_error(KeyError, "order_id")
    end
  end
end
