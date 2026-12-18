# frozen_string_literal: true

require "spec_helper"
require "dead_bro/http_instrumentation"

RSpec.describe "STAGING_ENDPOINT" do
  let(:instr) { DeadBro::HttpInstrumentation }
  let(:client) { DeadBro::Client.new(DeadBro::Configuration.new) }

  around do |example|
    saved = ENV.to_h.slice("STAGING_ENDPOINT", "USE_STAGING_ENDPOINT")
    ENV.delete("STAGING_ENDPOINT")
    ENV.delete("USE_STAGING_ENDPOINT")
    instr.instance_variable_set(:@staging_origin_cache, nil)
    example.run
  ensure
    ENV.delete("STAGING_ENDPOINT")
    ENV.delete("USE_STAGING_ENDPOINT")
    saved.each { |k, v| ENV[k] = v }
    instr.instance_variable_set(:@staging_origin_cache, nil)
  end

  def origin_for(value)
    ENV["STAGING_ENDPOINT"] = value
    instr.staging_origin
  end

  describe ".staging_origin" do
    it "is nil when unset or blank" do
      expect(instr.staging_origin).to be_nil
      expect(origin_for("  ")).to be_nil
    end

    it "drops a trailing slash and any path" do
      expect(origin_for("https://staging.example.com/")).to eq("https://staging.example.com")
      expect(origin_for("https://staging.example.com/foo/bar")).to eq("https://staging.example.com")
    end

    it "adds https:// to a value without a scheme" do
      expect(origin_for("staging.example.com")).to eq("https://staging.example.com")
    end

    it "keeps a non-default port and http" do
      expect(origin_for("http://staging.example.com:8080/")).to eq("http://staging.example.com:8080")
    end

    it "warns and returns nil for a non-http URL" do
      expect(DeadBro.logger).to receive(:warn).with(/not an http\(s\) URL/)
      expect(origin_for("ftp://staging.example.com")).to be_nil
    end

    it "warns when only the old USE_STAGING_ENDPOINT is set" do
      ENV["USE_STAGING_ENDPOINT"] = "1"
      expect(DeadBro.logger).to receive(:warn).with(/USE_STAGING_ENDPOINT is no longer read/).once
      expect(instr.staging_origin).to be_nil
      expect(instr.staging_origin).to be_nil
    end

    it "picks up a changed value" do
      expect(origin_for("https://a.example.com")).to eq("https://a.example.com")
      expect(origin_for("https://b.example.com")).to eq("https://b.example.com")
    end
  end

  describe "client endpoints" do
    it "use production when unset" do
      expect(client.send(:metrics_endpoint_url)).to eq("https://www.deadbro.com/apm/v2/metrics")
      expect(client.send(:monitor_endpoint_url)).to eq("https://www.deadbro.com/apm/v1/monitor")
    end

    it "use the staging origin when set, even without a scheme" do
      ENV["STAGING_ENDPOINT"] = "staging.example.com/"
      expect(client.send(:metrics_endpoint_url)).to eq("https://staging.example.com/apm/v2/metrics")
      expect(client.send(:monitor_endpoint_url)).to eq("https://staging.example.com/apm/v1/monitor")
    end
  end

  describe ".staging_request?" do
    before { ENV["STAGING_ENDPOINT"] = "https://staging.example.com" }

    it "matches any path on the staging host" do
      expect(instr.staging_request?("https://staging.example.com/apm/v1/metrics")).to be true
      expect(instr.staging_request?("https://STAGING.example.com/apm/v1/monitor")).to be true
    end

    it "ignores the host appearing elsewhere in the URL" do
      expect(instr.staging_request?("https://api.stripe.com/?ref=staging.example.com")).to be false
      expect(instr.staging_request?("https://staging.example.com.evil.io/")).to be false
    end

    it "is false when STAGING_ENDPOINT is unset" do
      ENV.delete("STAGING_ENDPOINT")
      expect(instr.staging_request?("https://staging.example.com/x")).to be false
    end
  end
end
