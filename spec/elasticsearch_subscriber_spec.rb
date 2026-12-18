# frozen_string_literal: true

require "spec_helper"

RSpec.describe DeadBro::ElasticsearchSubscriber do
  describe ".sanitize_path" do
    it "replaces the ids of a path" do
      expect(described_class.sanitize_path("/orders/_doc/42/_update")).to eq("/orders/_doc/{id}/_update")
    end

    # Like every outgoing URL (see Subscriber.outgoing_url).
    it "hides the secrets of a query string, and keeps the rest of it" do
      expect(described_class.sanitize_path("/customers/_search?q=city:lisbon&size=10&api_key=made-up-api-key"))
        .to eq("/customers/_search?q=city:lisbon&size=10&api_key=[FILTERED]")
    end

    it "is empty for no path" do
      expect(described_class.sanitize_path(nil)).to eq("")
    end
  end
end
