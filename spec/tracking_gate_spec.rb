# frozen_string_literal: true

require "spec_helper"
require "dead_bro/sql_tracking_middleware"
require "dead_bro/job_sql_tracking_middleware"
require "dead_bro/http_instrumentation"

# Whether a request or job will be sent is decided when it starts. One that
# can't be (the gem disabled, as when tracking is turned off for the app in the
# dashboard, or backing off) starts no tracking and builds no payload: before,
# a job built its whole payload, arguments sanitized and all, only for
# Client#post_metric to drop it. One that is excluded or sampled out stops its
# tracking as soon as its action (or job) starts; a sampled-out one that fails
# sends only its error.
RSpec.describe "Deciding at the start whether a request or job is sent" do
  let(:config) { DeadBro.configuration }
  let(:posted) { [] }
  let(:client) do
    instance_double(DeadBro::Client).tap do |double|
      allow(double).to receive(:post_metric) { |**kwargs| posted << built(kwargs) }
      allow(double).to receive(:post_heartbeat)
    end
  end

  def job(arguments = [{"account_id" => 7, "payload" => "x" * 500}])
    stub_const("ImportJob", Class.new do
      attr_reader :arguments

      def initialize(arguments)
        @arguments = arguments
      end

      def job_id
        "5f0c1c9e"
      end

      def queue_name
        "default"
      end

      def enqueued_at
      end
    end)
    ImportJob.new(arguments)
  end

  def events
    [DeadBro::Subscriber::EVENT_NAME, "start_processing.action_controller", "perform_start.active_job",
      DeadBro::JobSubscriber::JOB_EVENT_NAME, DeadBro::SqlSubscriber::SQL_EVENT_NAME] + DeadBro::CacheSubscriber::EVENTS
  end

  def reset_thread
    [DeadBro::SuperSample::REQUEST_KEY, DeadBro::SuperSample::JOB_KEY, DeadBro::SpanTracker::THREAD_KEY,
      DeadBro::SqlSubscriber::THREAD_LOCAL_KEY, DeadBro::SqlSubscriber::THREAD_LOCAL_AGGREGATES_KEY,
      DeadBro::SqlSubscriber::THREAD_LOCAL_CALL_COUNTS_KEY, DeadBro::SqlSubscriber::THREAD_LOCAL_TXN_EVENTS_KEY,
      DeadBro::SqlSubscriber::THREAD_LOCAL_EXPLAIN_PENDING_KEY, DeadBro::CacheSubscriber::THREAD_LOCAL_KEY,
      DeadBro::RedisSubscriber::THREAD_LOCAL_KEY, DeadBro::HttpInstrumentation::THREAD_LOCAL_KEY,
      DeadBro::ElasticsearchSubscriber::THREAD_LOCAL_KEY, DeadBro::ViewRenderingSubscriber::THREAD_LOCAL_KEY,
      DeadBro::ViewRenderingSubscriber::THREAD_LOCAL_AGGREGATES_KEY, DeadBro::WatchTracker::THREAD_LOCAL_EVENTS_KEY,
      DeadBro::WatchTracker::THREAD_LOCAL_ACTIVE_STACK_KEY, DeadBro::LightweightMemoryTracker::THREAD_LOCAL_KEY,
      DeadBro::GcTracker::THREAD_KEY, DeadBro::ArObjectTracker::THREAD_KEY,
      DeadBro::JobSubscriber::JOB_DECISION_KEY, DeadBro::SqlTrackingMiddleware::TRACKED_KEY,
      DeadBro::Subscriber::DECISION_KEY,
      DeadBro::TRACKING_START_TIME_KEY].each { |key| Thread.current[key] = nil }
  end

  before do
    DeadBro.reset_configuration!
    config.enabled = true
    config.sample_rate = 100
    events.each { |event| ActiveSupport::Notifications.unsubscribe(event) }
    reset_thread
    allow(DeadBro.logger).to receive(:print_log)
    DeadBro::Subscriber.subscribe!(client: client)
    DeadBro::JobSqlTrackingMiddleware.subscribe!
    DeadBro::JobSubscriber.subscribe!(client: client)
    DeadBro::SqlSubscriber.subscribe!
    DeadBro::CacheSubscriber.subscribe!
    DeadBro::SpanTracker.subscribe!
  end

  after do
    events.each { |event| ActiveSupport::Notifications.unsubscribe(event) }
    reset_thread
  end

  # What Active Job does for one job. Returns the payload sent for it.
  def perform(job)
    sent = posted.size
    ActiveSupport::Notifications.instrument("perform_start.active_job", job: job)
    begin
      ActiveSupport::Notifications.instrument(DeadBro::JobSubscriber::JOB_EVENT_NAME, job: job) { yield if block_given? }
    rescue RuntimeError
      # The job's own exception.
    end
    posted[sent]&.fetch(:payload)
  end

  # What Rails does for one request. Returns the payload sent for it.
  def request(controller: "OrdersController", action: "index", &body)
    sent = posted.size
    app = DeadBro::SqlTrackingMiddleware.new(lambda do |_env|
      payload = {controller: controller, action: action, format: "html", method: "GET", path: "/orders", status: 200}
      ActiveSupport::Notifications.instrument("start_processing.action_controller", payload)
      ActiveSupport::Notifications.instrument(DeadBro::Subscriber::EVENT_NAME, payload) { body&.call }
      [200, {}, ["ok"]]
    end)
    begin
      app.call({})
    rescue RuntimeError
      # The action's own exception, raised on through the middleware.
    end
    posted[sent]&.fetch(:payload)
  end

  def sql(statement = "SELECT * FROM accounts WHERE id = 7")
    ActiveSupport::Notifications.instrument("sql.active_record", sql: statement, name: "Account Load", connection_id: 1) {}
  end

  def turn_tracking_off(how)
    case how
    when :disabled then config.enabled = false
    when :backing_off then config.skip_until = Time.now.utc + 60
    end
  end

  describe "a job" do
    [:disabled, :backing_off].each do |how|
      context "while the gem is #{how.to_s.tr("_", " ")}" do
        before { turn_tracking_off(how) }

        it "starts no tracking and builds no payload" do
          expect(DeadBro::SqlSubscriber).not_to receive(:start_request_tracking)
          expect(DeadBro::LightweightMemoryTracker).not_to receive(:start_request_tracking)
          expect(DeadBro::GcTracker).not_to receive(:start_request_tracking)
          expect(DeadBro::ArObjectTracker).not_to receive(:start_request_tracking)
          expect(DeadBro::SuperSample).not_to receive(:start_job)
          expect(DeadBro::JobSubscriber).not_to receive(:job_arguments)
          expect(DeadBro::Sanitizer).not_to receive(:deep)
          expect(DeadBro::JobSubscriber).not_to receive(:memory_usage_mb)
          expect(DeadBro::JobSubscriber).not_to receive(:gc_stats)
          expect(DeadBro::JobSubscriber).not_to receive(:drain_job_tracking)
          tracking_in_job = nil

          perform(job) do
            sql
            tracking_in_job = DeadBro::SqlSubscriber.tracking_active?
          end

          expect(tracking_in_job).to be false
          expect(posted).to be_empty
        end

        it "doesn't send a failing job either, as Client#post_metric never did" do
          expect(DeadBro::JobSubscriber).not_to receive(:job_arguments)

          expect(perform(job) { raise "import failed" }).to be_nil
        end

        it "leaves no decision behind for the next job on the thread" do
          perform(job)

          expect(Thread.current[DeadBro::JobSubscriber::JOB_DECISION_KEY]).to be_nil
        end
      end
    end

    it "sends a heartbeat while disabled, once a minute, so the backend can turn tracking back on" do
      config.api_key = "key"
      config.enabled = false

      expect(client).to receive(:post_heartbeat).once do
        config.last_heartbeat_attempt_at = Time.now.utc
      end

      2.times { perform(job) }
    end

    it "sends a heartbeat while backing off, once a minute, so the gem notices when the limit is lifted" do
      config.api_key = "key"
      config.skip_until = Time.now.utc + 600

      expect(client).to receive(:post_heartbeat).once do
        config.last_heartbeat_attempt_at = Time.now.utc
      end

      2.times { perform(job) }
    end

    it "isn't sent when tracking was off as it started and on by its end" do
      config.enabled = false
      ActiveSupport::Notifications.instrument("perform_start.active_job", job: (import = job))
      config.enabled = true
      ActiveSupport::Notifications.instrument(DeadBro::JobSubscriber::JOB_EVENT_NAME, job: import) { sql }

      expect(posted).to be_empty
    end

    it "isn't sent, and releases its tracking, when tracking is turned off while it runs" do
      payload = perform(job) do
        sql
        config.enabled = false
      end

      expect(payload).to be_nil
      expect(DeadBro::SqlSubscriber.tracking_active?).to be false
    end

    context "while the gem is enabled" do
      it "is sent with its arguments, SQL, memory and GC data" do
        payload = perform(job) { 3.times { sql } }

        expect(posted.first[:force]).to be true
        expect(payload[:job_class]).to eq("ImportJob")
        expect(payload[:arguments].first["account_id"]).to eq(7)
        expect(payload[:sql_count]).to eq(3)
        expect(payload[:sql_queries]).not_to be_empty
        expect(payload[:memory_events]).to have_key(:memory_before)
        expect(payload[:gc_stats]).to have_key(:count)
        expect(payload[:status]).to eq("completed")
      end

      it "hides sensitive argument keys as before" do
        payload = perform(job([{"api_token" => "s3cret", "id" => 1}]))

        expect(payload[:arguments].first).to eq("api_token" => "[FILTERED]", "id" => 1)
      end

      it "sends a failing job that was sampled out with its error only, as nothing was tracked for it" do
        config.sample_rate = 0
        tracking_in_job = nil

        payload = perform(job) do
          2.times { sql }
          tracking_in_job = DeadBro::SqlSubscriber.tracking_active?
          raise "import failed"
        end

        expect(tracking_in_job).to be false
        expect(posted.first[:force]).to be true
        expect(payload[:error]).to be true
        expect(payload[:status]).to eq("failed")
        expect(payload[:message]).to eq("import failed")
        expect(payload[:fingerprint]).to be_a(String)
        expect(payload[:arguments].first["account_id"]).to eq(7)
        expect(payload[:sql_count]).to eq(0)
        expect(payload[:sql_queries]).to eq([])
      end

      it "starts no tracking for a job that was sampled out, and builds nothing when it didn't fail" do
        config.sample_rate = 0
        expect(DeadBro::SqlSubscriber).not_to receive(:start_request_tracking)
        expect(DeadBro::GcTracker).not_to receive(:start_request_tracking)
        expect(DeadBro::LightweightMemoryTracker).not_to receive(:start_request_tracking)
        expect(DeadBro::JobSubscriber).not_to receive(:job_arguments)
        expect(DeadBro::JobSubscriber).not_to receive(:drain_job_tracking)

        expect(perform(job) { sql }).to be_nil
        expect(DeadBro::SqlSubscriber.tracking_active?).to be false
        expect(Thread.current[DeadBro::JobSubscriber::JOB_DECISION_KEY]).to be_nil
      end

      it "rolls the sample rate once, when the job starts" do
        config.sample_rate = 50
        expect(config).to receive(:should_sample?).with("ImportJob#perform").once.and_return(true)

        expect(perform(job) { sql }[:sql_count]).to eq(1)
      end

      it "starts no tracking for an excluded job, and doesn't send its error either" do
        config.excluded_jobs = ["ImportJob"]
        expect(DeadBro::SqlSubscriber).not_to receive(:start_request_tracking)

        expect(perform(job) { raise "import failed" }).to be_nil
      end

      it "doesn't take the SQL tracking of the request a sampled-out job runs inside" do
        config.sample_rates_by_type = {"ImportJob#perform" => 0}

        payload = request do
          sql
          perform(job) { sql }
          sql
        end

        expect(payload[:sql_count]).to eq(3)
      end

      it "sends a super sample whatever the sample rate" do
        config.sample_rate = 0
        config.super_samples_by_type = {"ImportJob#perform" => 1}
        allow(DeadBro::SuperSample).to receive(:rand).with(1..100).and_return(1)

        expect(perform(job) { sql }).to include(super_sample: true)
      end
    end

    it "is decided when it finishes, and sent, on a backend that emits no perform_start" do
      ActiveSupport::Notifications.instrument(DeadBro::JobSubscriber::JOB_EVENT_NAME, job: job)

      expect(posted.size).to eq(1)
      expect(posted.first[:payload][:arguments].first["account_id"]).to eq(7)
    end

    it "is not sent on such a backend while the gem is disabled" do
      config.enabled = false
      expect(DeadBro::JobSubscriber).not_to receive(:job_arguments)

      ActiveSupport::Notifications.instrument(DeadBro::JobSubscriber::JOB_EVENT_NAME, job: job)

      expect(posted).to be_empty
    end
  end

  describe "a request" do
    [:disabled, :backing_off].each do |how|
      context "while the gem is #{how.to_s.tr("_", " ")}" do
        before { turn_tracking_off(how) }

        it "starts no tracking and builds no payload" do
          expect(DeadBro::SqlSubscriber).not_to receive(:start_request_tracking)
          expect(DeadBro::LightweightMemoryTracker).not_to receive(:start_request_tracking)
          expect(DeadBro::GcTracker).not_to receive(:start_request_tracking)
          expect(DeadBro::SpanTracker).not_to receive(:start_request)
          expect(DeadBro::Subscriber).not_to receive(:drain_request_tracking)
          expect(DeadBro::Subscriber).not_to receive(:memory_usage_mb)
          expect(DeadBro::Subscriber).not_to receive(:gc_stats)
          tracking_in_action = nil

          request do
            sql
            tracking_in_action = DeadBro::SqlSubscriber.tracking_active?
          end

          expect(tracking_in_action).to be false
          expect(posted).to be_empty
          expect(Thread.current[DeadBro::SqlTrackingMiddleware::TRACKED_KEY]).to be_nil
        end

        it "doesn't send a failing request either" do
          expect(request { raise "boom" }).to be_nil
        end
      end
    end

    it "sends a heartbeat while disabled, once a minute" do
      config.api_key = "key"
      config.enabled = false

      expect(client).to receive(:post_heartbeat).once do
        config.last_heartbeat_attempt_at = Time.now.utc
      end

      2.times { request }
    end

    it "sends a heartbeat while backing off, once a minute, so the gem notices when the limit is lifted" do
      config.api_key = "key"
      config.skip_until = Time.now.utc + 600

      expect(client).to receive(:post_heartbeat).once do
        config.last_heartbeat_attempt_at = Time.now.utc
      end

      2.times { request }
    end

    context "while the gem is enabled" do
      it "is sent with its SQL" do
        payload = request { 2.times { sql } }

        expect(payload[:controller]).to eq("OrdersController")
        expect(payload[:sql_count]).to eq(2)
        expect(payload[:memory_events]).to have_key(:memory_before)
      end

      it "sends a failing request that was sampled out with its error only, as its tracking stopped when its action started" do
        config.sample_rate = 0
        tracking_in_action = nil

        payload = request do
          sql
          tracking_in_action = DeadBro::SqlSubscriber.tracking_active?
          raise "boom"
        end

        expect(tracking_in_action).to be false
        expect(posted.first[:force]).to be true
        expect(payload[:error]).to be true
        expect(payload[:controller]).to eq("OrdersController")
        expect(payload[:sql_count]).to eq(0)
        expect(payload[:sql_queries]).to eq([])
        expect(payload[:spans]).to be_nil
      end

      it "stops tracking a sampled-out request when its action starts, and builds nothing when it didn't fail" do
        config.sample_rate = 0
        expect(DeadBro::SqlSubscriber).not_to receive(:start_explain_background)
        expect(DeadBro::Subscriber).not_to receive(:capture_request)
        tracking_in_action = nil
        span_tracking_in_action = nil

        payload = request do
          sql
          tracking_in_action = DeadBro::SqlSubscriber.tracking_active?
          span_tracking_in_action = !DeadBro::SpanTracker.tracking_context.nil?
        end

        expect(payload).to be_nil
        expect(tracking_in_action).to be false
        expect(span_tracking_in_action).to be false
        expect(Thread.current[DeadBro::Subscriber::DECISION_KEY]).to be_nil
      end

      it "rolls the sample rate once, when the action starts" do
        config.sample_rate = 50
        expect(config).to receive(:should_sample?).with("OrdersController#index").once.and_return(true)

        expect(request { sql }[:sql_count]).to eq(1)
      end

      it "applies a per-type sample rate when the action starts" do
        config.sample_rates_by_type = {"OrdersController#index" => 0}

        expect(request { sql }).to be_nil
        expect(request(controller: "OrdersController", action: "show") { sql }[:sql_count]).to eq(1)
      end

      it "stops tracking an excluded request when its action starts, and doesn't send its error either" do
        config.excluded_controllers = ["OrdersController"]
        tracking_in_action = nil

        payload = request do
          tracking_in_action = DeadBro::SqlSubscriber.tracking_active?
          raise "boom"
        end

        expect(payload).to be_nil
        expect(tracking_in_action).to be false
      end

      it "sends a super sample whatever the sample rate" do
        config.sample_rate = 0
        config.super_samples_by_type = {"OrdersController#index" => 1}
        allow(DeadBro::SuperSample).to receive(:rand).with(1..100).and_return(1)

        payload = request { sql }

        expect(payload).to include(super_sample: true)
        expect(payload[:sql_count]).to eq(1)
      end
    end
  end
end
