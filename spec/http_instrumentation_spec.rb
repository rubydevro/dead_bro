# frozen_string_literal: true

require "spec_helper"
require "dead_bro/http_instrumentation"

RSpec.describe DeadBro::HttpInstrumentation do
  before do
    Thread.current[:dead_bro_http_events] = []
    Thread.current[DeadBro::TRACKING_START_TIME_KEY] = Time.now
  end

  after do
    Thread.current[:dead_bro_http_events] = nil
    Thread.current[DeadBro::TRACKING_START_TIME_KEY] = nil
  end

  describe ".elasticsearch_host?" do
    it "detects port 9200" do
      expect(described_class.elasticsearch_host?("myserver", 9200)).to be true
    end

    it "detects *.elastic.co hostname" do
      expect(described_class.elasticsearch_host?("cluster.elastic.co", 443)).to be true
    end

    it "detects *.es.amazonaws.com hostname" do
      expect(described_class.elasticsearch_host?("domain.es.amazonaws.com", 443)).to be true
    end

    it "detects host containing 'elasticsearch'" do
      expect(described_class.elasticsearch_host?("my-elasticsearch-host.internal", 443)).to be true
    end

    it "returns false for regular hosts" do
      expect(described_class.elasticsearch_host?("api.stripe.com", 443)).to be false
    end

    it "returns false for nil host" do
      expect(described_class.elasticsearch_host?(nil, 443)).to be false
    end
  end

  describe ".typesense_host?" do
    it "detects port 8108" do
      expect(described_class.typesense_host?("localhost", 8108)).to be true
    end

    it "detects *.typesense.io hostname" do
      expect(described_class.typesense_host?("cluster.typesense.io", 443)).to be true
    end

    it "returns false for regular hosts" do
      expect(described_class.typesense_host?("api.example.com", 443)).to be false
    end

    it "returns false for nil host" do
      expect(described_class.typesense_host?(nil, 443)).to be false
    end
  end

  # The secrets of a query string aren't recorded; the ids, search terms and
  # page numbers that tell one call from another are.
  describe ".safe_url" do
    def app_filter_parameters(filters)
      app_config = double("Rails::Application::Configuration", filter_parameters: filters)
      stub_const("Rails", double("Rails", application: double("Rails::Application", config: app_config)))
    end

    it "replaces the values whose name says they are secrets, and keeps the others" do
      expect(described_class.safe_url("https://api.example.com/v2/events.json?size=200&page=0&city=Lisbon&apikey=made-up-api-key"))
        .to eq("https://api.example.com/v2/events.json?size=200&page=0&city=Lisbon&apikey=[FILTERED]")
    end

    it "knows the names other services use, in their spellings" do
      url = "https://api.example.com/v1/files?order_id=42&accessToken=made-up&client_secret=made-up&X-Amz-Signature=made-up&" \
        "X-Amz-Expires=300&sig=made-up&user%5Bpassword%5D=made-up&key=made-up&sort_key=name&keyword=vans"

      expect(described_class.safe_url(url)).to eq(
        "https://api.example.com/v1/files?order_id=42&accessToken=[FILTERED]&client_secret=[FILTERED]&X-Amz-Signature=[FILTERED]&" \
        "X-Amz-Expires=300&sig=[FILTERED]&user%5Bpassword%5D=[FILTERED]&key=[FILTERED]&sort_key=name&keyword=vans"
      )
    end

    # Another service calls its key what it likes (appid, k, ...).
    it "replaces a value that looks like a key, whatever it is called" do
      url = "https://weather.example.com/data?q=Lisbon&appid=0123456789abcdef0123456789abcdef&k=AbCdEf0123456789GhIjKlMnOpQrStUvWx&" \
        "jwt_like=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJkYW5hIn0.c2lnbmF0dXJl&order=550e8400-e29b-41d4-a716-446655440000"

      expect(described_class.safe_url(url)).to eq(
        "https://weather.example.com/data?q=Lisbon&appid=[FILTERED]&k=[FILTERED]&jwt_like=[FILTERED]&order=550e8400-e29b-41d4-a716-446655440000"
      )
    end

    it "replaces a value that holds a secret under its name, escaped or not" do
      url = "https://api.example.com/login?next=https%3A%2F%2Fapp.example.com%2Fdone%3Ftoken%3Dmade-up-token&state=open"

      expect(described_class.safe_url(url)).to eq("https://api.example.com/login?next=[FILTERED]&state=open")
    end

    it "replaces the values the app's filter_parameters name" do
      app_filter_parameters([:passw, :email])

      expect(described_class.safe_url("https://crm.example.com/contacts?email=dana@example.com&page=2;work_email=dana@example.com;size=5&sort=name"))
        .to eq("https://crm.example.com/contacts?email=[FILTERED]&page=2;work_email=[FILTERED]&sort=name")
    end

    it "removes the credentials, also with an @ in the password" do
      expect(described_class.safe_url("https://billing:made-up@password@api.example.com/v1/invoices?status=open"))
        .to eq("https://api.example.com/v1/invoices?status=open")
    end

    it "removes the fragment" do
      expect(described_class.safe_url("https://api.example.com/callback#access_token=made-up-token"))
        .to eq("https://api.example.com/callback")
    end

    it "keeps a URL with nothing to hide as it is" do
      ["https://api.example.com/v1/users/@me", "https://files.example.com/reports?uploads", "https://api.example.com/v1/items?debug&page="].each do |url|
        expect(described_class.safe_url(url)).to eq(url)
      end
    end

    it "takes a path as well as a full URL" do
      expect(described_class.safe_url("/v1/geocode?q=Lisbon&key=made-up-api-key")).to eq("/v1/geocode?q=Lisbon&key=[FILTERED]")
    end

    it "is nil for no URL" do
      expect(described_class.safe_url(nil)).to be_nil
    end
  end

  describe "the URL a Net::HTTP request is recorded with" do
    before { install_net_http_hook }

    def recorded
      Thread.current[:dead_bro_http_events].map { |event| event.values_at(:url, :path) }
    end

    it "has no secret in its query" do
      with_http_server do |port|
        Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/v2/events.json?size=200&page=0&apikey=made-up-api-key"))

        expect(recorded).to eq([["http://127.0.0.1:#{port}/v2/events.json?size=200&page=0&apikey=[FILTERED]", "/v2/events.json"]])
      end
    end

    # As HTTParty builds its requests.
    it "has none either when the request is built from a path" do
      with_http_server do |port|
        Net::HTTP.start("127.0.0.1", port) { |http| http.request(Net::HTTP::Get.new("/v1/geocode?q=Lisbon&key=made-up-api-key")) }

        expect(recorded).to eq([["http://127.0.0.1:#{port}/v1/geocode?q=Lisbon&key=[FILTERED]", "/v1/geocode"]])
      end
    end

    # URI.parse takes ASCII only.
    it "hides the secrets of a path that doesn't make a URL" do
      with_http_server do |port|
        Net::HTTP.start("127.0.0.1", port) { |http| http.request(Net::HTTP::Get.new("/v1/search?q=café&key=made-up-api-key")) }

        expect(recorded).to eq([[nil, "/v1/search?q=café&key=[FILTERED]"]])
      end
    end
  end

  describe ".install_typhoeus!" do
    it "records a request's URL without its credentials and the secrets of its query" do
      typhoeus_request = Class.new do
        attr_reader :url, :options

        def initialize(url)
          @url = url
          @options = {method: :get}
        end

        def run
          Struct.new(:code).new(200)
        end
      end
      stub_const("Typhoeus", Module.new.tap { |typhoeus| typhoeus.const_set(:Request, typhoeus_request) })
      described_class.install_typhoeus!(DeadBro.client)

      Typhoeus::Request.new("https://billing:made-up-password@api.example.com/v1/invoices?status=open&token=made-up-token").run

      expect(Thread.current[:dead_bro_http_events].map { |event| event[:url] })
        .to eq(["https://api.example.com/v1/invoices?status=open&token=[FILTERED]"])
    end
  end

  describe ".install_faraday!" do
    before do
      unless defined?(::Faraday)
        faraday_middleware_base = Class.new do
          def initialize(app)
            @app = app
          end
        end
        faraday_stub = Module.new
        faraday_stub.const_set(:Middleware, faraday_middleware_base)

        handler_record = Struct.new(:klass)
        builder_stub = Class.new do
          attr_reader :handlers
          define_method(:initialize) { @handlers = [] }
          define_method(:use) { |klass| @handlers << handler_record.new(klass) }
        end
        connection_stub = Class.new do
          attr_reader :builder
          define_method(:initialize) do |url = nil, options = {}, &block|
            @builder = builder_stub.new
          end
        end
        faraday_stub.const_set(:Connection, connection_stub)
        stub_const("Faraday", faraday_stub)
      end
    end

    it "defines DeadBro::FaradayMiddleware constant" do
      described_class.install_faraday!(DeadBro.client)
      expect(defined?(DeadBro::FaradayMiddleware)).to be_truthy
    end

    it "prepends FaradayInstrumentation into Faraday::Connection" do
      described_class.install_faraday!(DeadBro.client)
      expect(::Faraday::Connection.ancestors).to include(DeadBro::FaradayInstrumentation)
    end

    it "injects middleware into new Faraday connections" do
      described_class.install_faraday!(DeadBro.client)
      conn = ::Faraday::Connection.new
      expect(conn.builder.handlers.map(&:klass)).to include(DeadBro::FaradayMiddleware)
    end

    it "records a request's URL without the secrets of its query" do
      described_class.install_faraday!(DeadBro.client)
      env_class = Struct.new(:url, :method)
      adapter = ->(_env) { Struct.new(:status).new(200) }

      DeadBro::FaradayMiddleware.new(adapter).call(env_class.new(URI("https://api.example.com/v1/rates?base=EUR&access_key=made-up-api-key"), :get))

      expect(Thread.current[:dead_bro_http_events].map { |event| event.values_at(:url, :path) })
        .to eq([["https://api.example.com/v1/rates?base=EUR&access_key=[FILTERED]", "/v1/rates"]])
    end

    # Recording runs in an ensure around the host's request, where anything that
    # escapes would replace the host's response; see DeadBro::CONTAINED_ERRORS.
    it "returns the host's response even when recording the request raises" do
      described_class.install_faraday!(DeadBro.client)
      response = double("Faraday::Response", status: 200)
      env = double("Faraday::Env")
      allow(env).to receive(:url).and_raise(SystemStackError)

      middleware = DeadBro::FaradayMiddleware.new(->(_env) { response })

      expect(middleware.call(env)).to equal(response)
    end

    # Faraday's default adapter sends the request with Net::HTTP, whose hook
    # would record the same request a second time.
    it "records a request Faraday sends through Net::HTTP once" do
      install_net_http_hook
      described_class.install_faraday!(DeadBro.client)
      env_class = Struct.new(:url, :method)
      net_http_adapter = lambda do |env|
        response = Net::HTTP.get_response(env.url)
        Struct.new(:status).new(response.code.to_i)
      end

      with_http_server do |port|
        DeadBro::FaradayMiddleware.new(net_http_adapter).call(env_class.new(URI("http://127.0.0.1:#{port}/rates"), :get))
        Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/health"))
      end

      events = Thread.current[:dead_bro_http_events]
      expect(events.map { |event| [event[:library], event[:path], event[:status]] })
        .to eq([["faraday", "/rates", 200], ["net_http", "/health", 200]])
      expect(events.first[:start_offset_ms]).to be_a(Float)
      expect(Thread.current[described_class::IN_FARADAY_KEY]).to be_nil
    end

    # The Faraday middleware leaves out localhost; Typhoeus's hook records it,
    # so a request sent through that adapter must still reach the hook.
    it "leaves a request it doesn't record to the adapter's own hook" do
      typhoeus_request = Class.new do
        attr_reader :url, :options

        def initialize(url)
          @url = url
          @options = {method: :get}
        end

        def run
          Struct.new(:code).new(200)
        end
      end
      stub_const("Typhoeus", Module.new.tap { |typhoeus| typhoeus.const_set(:Request, typhoeus_request) })
      described_class.install_typhoeus!(DeadBro.client)
      described_class.install_faraday!(DeadBro.client)
      env_class = Struct.new(:url, :method)
      typhoeus_adapter = lambda do |env|
        Struct.new(:status).new(Typhoeus::Request.new(env.url.to_s).run.code)
      end

      %w[localhost 127.0.0.1].each do |host|
        DeadBro::FaradayMiddleware.new(typhoeus_adapter).call(env_class.new(URI("http://#{host}:8080/rates"), :get))
      end

      events = Thread.current[:dead_bro_http_events]
      expect(events.map { |event| [event[:library], event[:url]] })
        .to eq([["typhoeus", "http://localhost:8080/rates"], ["faraday", "http://127.0.0.1:8080/rates"]])
    end
  end

  def install_net_http_hook
    installed = Net::HTTP.ancestors.any? do |mod|
      mod.instance_methods(false).include?(:request) &&
        mod.instance_method(:request).source_location&.first&.end_with?("dead_bro/http_instrumentation.rb")
    end
    described_class.install_net_http!(DeadBro.client) unless installed
  end

  # A server on 127.0.0.1 answering 200 to every request.
  def with_http_server
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      loop do
        client = server.accept
        while (line = client.gets) && line != "\r\n"
        end
        client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        client.close
      end
    rescue IOError, SystemCallError
    end
    yield server.addr[1]
  ensure
    server&.close
    thread&.kill
  end

  describe "elasticsearch host detection does not add to http_outgoing" do
    it "skips ES hosts so they go to ElasticsearchSubscriber instead" do
      expect(described_class.elasticsearch_host?("localhost", 9200)).to be true
      expect(described_class.elasticsearch_host?("my-cluster.elastic.co", 443)).to be true
    end
  end
end
