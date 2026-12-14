# frozen_string_literal: true

require "spec_helper"

RSpec.describe DeadBro::RedisSubscriber do
  after { Thread.current[described_class::THREAD_LOCAL_KEY] = nil }

  describe ".extract_command" do
    it "takes the command, its key and the number of its arguments" do
      expect(described_class.extract_command(command: [:set, "cart:42", "3 items"]))
        .to eq(command: "SET", key: "cart:42", args_count: 2)
    end

    it "doesn't take what follows AUTH for a key" do
      expect(described_class.extract_command(command: [:auth, "made-up-password"]))
        .to eq(command: "AUTH", key: nil, args_count: 1)
      expect(described_class.extract_command(command: ["AUTH", "worker", "made-up-password"]))
        .to eq(command: "AUTH", key: nil, args_count: 2)
    end
  end

  # redis-rb 4 opens its connection inside the first command that needs one,
  # and sends AUTH through the same `call` the commands go through.
  it "records a connection opened during a request without its password" do
    client = Class.new do
      def initialize
        @db = 0
        @connected = false
      end

      def call(command)
        unless @connected
          @connected = true
          call([:auth, "made-up-password"])
        end
        (command.first == :get) ? "hello" : "OK"
      end
    end
    stub_const("Redis::Client", client)
    described_class.install_redis_client!
    described_class.start_request_tracking

    expect(Redis::Client.new.call([:get, "greeting"])).to eq("hello")

    events = described_class.stop_request_tracking
    expect(events.map { |event| event.values_at(:command, :key, :args_count) }).to eq([["AUTH", nil, 1], ["GET", "greeting", 1]])
  end
end
