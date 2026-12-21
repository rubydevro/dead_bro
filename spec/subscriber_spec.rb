# frozen_string_literal: true

require "spec_helper"

RSpec.describe DeadBro::Subscriber do
  describe ".sanitize_string" do
    it "strips null bytes" do
      expect(described_class.sanitize_string("foo\x00bar")).to eq("foobar")
    end

    it "strips multiple null bytes" do
      expect(described_class.sanitize_string("\x00foo\x00bar\x00")).to eq("foobar")
    end

    it "leaves normal strings unchanged" do
      expect(described_class.sanitize_string("hello world")).to eq("hello world")
    end

    it "leaves other control characters unchanged" do
      expect(described_class.sanitize_string("line1\nline2\ttabbed")).to eq("line1\nline2\ttabbed")
    end

    it "converts nil to empty string" do
      expect(described_class.sanitize_string(nil)).to eq("")
    end

    it "converts non-string to string and strips null bytes" do
      expect(described_class.sanitize_string(:"foo\x00bar")).to eq("foobar")
    end
  end

  describe ".truncate_value" do
    it "strips null bytes from string values" do
      expect(described_class.truncate_value("foo\x00bar")).to eq("foobar")
    end

    it "strips null bytes recursively in hashes" do
      result = described_class.truncate_value({ page: "../../etc/passwd\x00.php" })
      expect(result[:page]).to eq("../../etc/passwd.php")
    end

    it "strips null bytes recursively in arrays" do
      result = described_class.truncate_value(["clean", "bad\x00value"])
      expect(result).to eq(["clean", "badvalue"])
    end

    it "truncates long strings" do
      long = "a" * 300
      result = described_class.truncate_value(long)
      expect(result.length).to be <= 205
      expect(result).to end_with("…")
    end

    it "passes through numeric values unchanged" do
      expect(described_class.truncate_value(42)).to eq(42)
      expect(described_class.truncate_value(3.14)).to eq(3.14)
    end

    it "passes through nil unchanged" do
      expect(described_class.truncate_value(nil)).to be_nil
    end
  end

  describe ".safe_path" do
    it "strips null bytes from path" do
      data = { path: "/videos?page=../../etc/passwd\x00.php" }
      expect(described_class.safe_path(data)).to eq("/videos?page=../../etc/passwd.php")
    end

    it "returns empty string on error" do
      expect(described_class.safe_path({})).to eq("")
    end
  end

  describe ".safe_request_host" do
    Req = Struct.new(:host)

    it "reads request.host from the request object" do
      data = { request: Req.new("App.Example.COM") }
      expect(described_class.safe_request_host(data)).to eq("app.example.com")
    end

    it "falls back to HTTP_HOST from a headers hash and strips the port" do
      data = { headers: { "HTTP_HOST" => "shop.example.com:3000" } }
      expect(described_class.safe_request_host(data)).to eq("shop.example.com")
    end

    it "falls back to the env hash" do
      data = { env: { "HTTP_HOST" => "api.example.com" } }
      expect(described_class.safe_request_host(data)).to eq("api.example.com")
    end

    it "drops userinfo but keeps an IPv6 literal intact" do
      expect(described_class.safe_request_host({ request: Req.new("user@host.example.com") })).to eq("host.example.com")
      expect(described_class.safe_request_host({ headers: { "HTTP_HOST" => "[::1]:3000" } })).to eq("[::1]")
    end

    it "strips null bytes and returns empty string when absent" do
      expect(described_class.safe_request_host({ request: Req.new("ex\x00ample.com") })).to eq("example.com")
      expect(described_class.safe_request_host({})).to eq("")
    end
  end

  # Rails' process_action payload has no :request_id key: the id is on the
  # request it carries.
  describe ".safe_request_id" do
    def request_with(id)
      Struct.new(:request_id).new(id)
    end

    it "reads the id Rails gave the request" do
      data = {request: request_with("5c1f0b6e-2a57-4b8f-9d3e-7a41c0e8f216")}

      expect(described_class.safe_request_id(data)).to eq("5c1f0b6e-2a57-4b8f-9d3e-7a41c0e8f216")
    end

    it "reads it from the headers on Rails 6.0, which doesn't pass the request" do
      data = {headers: {"action_dispatch.request_id" => "9f3a2c71-0d4e-4b1a-8c55-e2b7d6a90f13"}}

      expect(described_class.safe_request_id(data)).to eq("9f3a2c71-0d4e-4b1a-8c55-e2b7d6a90f13")
    end

    it "is nil when the request has none" do
      expect(described_class.safe_request_id({})).to be_nil
      expect(described_class.safe_request_id({request: request_with(nil)})).to be_nil
      expect(described_class.safe_request_id({request: request_with("")})).to be_nil
    end

    it "strips null bytes and keeps 255 characters" do
      expect(described_class.safe_request_id({request: request_with("checkout\x00-41")})).to eq("checkout-41")
      expect(described_class.safe_request_id({request: request_with("a" * 300)})).to eq("a" * 255)
    end
  end

  describe "the request id in what is sent" do
    let(:posted) { [] }
    let(:client) do
      instance_double(DeadBro::Client).tap do |double|
        # Built as the dispatcher worker builds it (RequestCapture#to_payload).
        allow(double).to receive(:post_metric) { |**kwargs| posted << kwargs[:payload].to_payload }
        allow(double).to receive(:post_heartbeat)
      end
    end
    let(:request) do
      double("ActionDispatch::Request", request_id: "5c1f0b6e-2a57-4b8f-9d3e-7a41c0e8f216", env: {},
        filtered_path: "/orders/7", host: "shop.example.com", user_agent: "Mozilla/5.0")
    end

    before do
      DeadBro.reset_configuration!
      DeadBro.configuration.enabled = true
      DeadBro.configuration.sample_rate = 100
      ActiveSupport::Notifications.unsubscribe(described_class::EVENT_NAME)
      Thread.current[DeadBro::SqlSubscriber::THREAD_LOCAL_EXPLAIN_PENDING_KEY] = nil
      described_class.subscribe!(client: client)
    end

    after { ActiveSupport::Notifications.unsubscribe(described_class::EVENT_NAME) }

    def process_action(**extra, &action)
      ActiveSupport::Notifications.instrument(
        described_class::EVENT_NAME,
        controller: "OrdersController", action: "show", format: "html", method: "GET", status: 200,
        path: "/orders/7", request: request, **extra
      ) { action&.call }
    rescue KeyError
      # The action's own exception.
    end

    it "comes with a request" do
      process_action

      expect(posted.size).to eq(1)
      expect(posted.first[:request_id]).to eq("5c1f0b6e-2a57-4b8f-9d3e-7a41c0e8f216")
    end

    it "comes with a request whose action raised" do
      process_action { raise KeyError, "order_id" }

      expect(posted.size).to eq(1)
      expect(posted.first).to include(error: true, request_id: "5c1f0b6e-2a57-4b8f-9d3e-7a41c0e8f216")
    end

    it "goes into the memory sample kept for leak detection" do
      DeadBro.configuration.memory_tracking_enabled = true
      allow(DeadBro::MemoryLeakDetector).to receive(:sample_due?).and_return(true)
      expect(DeadBro::MemoryLeakDetector).to receive(:record_memory_sample)
        .with(hash_including(request_id: "5c1f0b6e-2a57-4b8f-9d3e-7a41c0e8f216"))

      process_action
    end
  end

  describe ".safe_params" do
    it "strips null bytes from param values" do
      data = { params: { "page" => "../../etc/passwd\x00.php" } }
      result = described_class.safe_params(data)
      expect(result["page"]).to eq("../../etc/passwd.php")
    end

    it "returns empty hash when params is nil" do
      expect(described_class.safe_params({})).to eq({})
    end

    it "redacts sensitive keys" do
      data = { params: { "password" => "secret", "name" => "alice" } }
      result = described_class.safe_params(data)
      expect(result["password"]).to eq("[FILTERED]")
      expect(result["name"]).to eq("alice")
    end

    it "redacts sensitive keys nested at any level" do
      data = { params: { "user" => { "password" => "secret", "api_key" => "abc", "email" => "a@b.co" } } }
      result = described_class.safe_params(data)
      expect(result["user"]["password"]).to eq("[FILTERED]")
      expect(result["user"]["api_key"]).to eq("[FILTERED]")
      expect(result["user"]["email"]).to eq("a@b.co")
    end

    it "does not redact innocent keys that merely contain a sensitive substring" do
      data = { params: { "passenger_count" => 3, "cardinality" => 7 } }
      result = described_class.safe_params(data)
      expect(result["passenger_count"]).to eq(3)
      expect(result["cardinality"]).to eq(7)
    end

    it "keeps the params, still redacted, when a key isn't valid UTF-8" do
      bad_key = "na\xA1me".dup.force_encoding(Encoding::UTF_8)
      data = { params: { bad_key => "x", "password" => "secret", "page" => "2" } }

      expect(described_class.safe_params(data)).to eq(
        "na�me" => "x",
        "password" => "[FILTERED]",
        "page" => "2"
      )
    end
  end

  describe ".extract_user_id" do
    let(:request_with) { ->(env) { Struct.new(:env).new(env) } }

    it "reads the signed-in user from Warden in the request's env" do
      warden = double("Warden::Proxy", user: double("User", id: 42))

      expect(described_class.extract_user_id({request: request_with.call({"warden" => warden})})).to eq(42)
    end

    it "returns nil without raising when there is no Warden or nobody is signed in" do
      raised = []
      trace = TracePoint.new(:raise) { |tp| raised << tp.raised_exception }

      trace.enable do
        expect(described_class.extract_user_id({request: request_with.call({})})).to be_nil
        expect(described_class.extract_user_id({request: request_with.call({"warden" => double(user: nil)})})).to be_nil
      end
      expect(raised).to be_empty
    end
  end
end
