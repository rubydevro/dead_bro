# frozen_string_literal: true

require "uri"
require "net/http"

module DeadBro
  module HttpInstrumentation
    EVENT_NAME = "outgoing.http"
    THREAD_LOCAL_KEY = :dead_bro_http_events
    MAX_TRACKED_EVENTS = 1000
    # Set while DeadBro's Faraday middleware runs the request: the adapter's
    # own Net::HTTP or Typhoeus call is that request, recorded once by the
    # middleware.
    IN_FARADAY_KEY = :dead_bro_http_in_faraday

    def self.install!(client: Client.new)
      install_net_http!(client)
      install_typhoeus!(client) if defined?(::Typhoeus)
      install_faraday!(client) if defined?(::Faraday)
    rescue
      # Never raise from instrumentation install
    end

    def self.install_net_http!(client)
      mod = Module.new do
        define_method(:request) do |req, body = nil, &block|
          start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          wall_start = Time.now
          response = nil
          error = nil
          begin
            response = super(req, body, &block)
            response
          rescue Exception => e
            error = e
            raise
          ensure
            finish_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            duration_ms = ((finish_time - start_time) * 1000.0).round(2)
            begin
              uri = begin
                URI.parse(req.uri ? req.uri.to_s : "http://#{@address}:#{@port}#{req.path}")
              rescue
                nil
              end

              host = (uri && uri.host) || @address
              port = (uri && uri.port) || @port
              is_es_host = DeadBro::HttpInstrumentation.elasticsearch_host?(host, port)
              # Skip localhost/internal only for non-ES hosts. ES on localhost (e.g. port 9200)
              # must still be tracked; only skip the deadbro backend itself.
              skip_instrumentation = !is_es_host && uri && (uri.to_s.include?("localhost") || DeadBro::HttpInstrumentation.staging_request?(uri.to_s))

              tracking_start = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
              start_offset_ms = tracking_start ? ((wall_start - tracking_start) * 1000.0).round(2) : nil

              if Thread.current[DeadBro::HttpInstrumentation::IN_FARADAY_KEY]
                # Faraday sent it through this adapter; DeadBro's Faraday
                # middleware around the request records it.
                nil
              elsif is_es_host
                # Route to elasticsearch subscriber instead of http_outgoing
                if Thread.current[DeadBro::ElasticsearchSubscriber::THREAD_LOCAL_KEY]
                  path = (uri && uri.path) || req.path
                  DeadBro::ElasticsearchSubscriber.record(
                    method: req.method,
                    path: path,
                    status: response && response.code.to_i,
                    duration_ms: duration_ms,
                    start_offset_ms: start_offset_ms
                  )
                end
              elsif !skip_instrumentation
                lib = DeadBro::HttpInstrumentation.typesense_host?(host, port) ? "typesense" : "net_http"
                payload = {
                  library: lib,
                  method: req.method,
                  url: DeadBro::HttpInstrumentation.safe_url(uri),
                  host: host,
                  # req.path has the query string in it.
                  path: (uri && uri.path) || DeadBro::HttpInstrumentation.safe_url(req.path),
                  status: response && response.code.to_i,
                  duration_ms: duration_ms,
                  start_offset_ms: start_offset_ms,
                  exception: error && error.class.name
                }
                parent_id = DeadBro::SpanTracker.current_id
                payload[:parent_id] = parent_id if parent_id
                if Thread.current[THREAD_LOCAL_KEY] && DeadBro::HttpInstrumentation.should_continue_tracking?
                  Thread.current[THREAD_LOCAL_KEY] << payload
                end
              end
            rescue *DeadBro::CONTAINED_ERRORS
            end
          end
        end
      end

      ::Net::HTTP.prepend(mod) unless ::Net::HTTP.ancestors.include?(mod)
    end

    def self.install_typhoeus!(client)
      mod = Module.new do
        define_method(:run) do |*args|
          start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          response = nil
          begin
            response = super(*args)
            response
          ensure
            finish_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            duration_ms = ((finish_time - start_time) * 1000.0).round(2)
            begin
              req_url = if respond_to?(:url)
                url
              else
                (respond_to?(:base_url) ? base_url : nil)
              end

              # Inside DeadBro's Faraday middleware, which records the request.
              skip_instrumentation = Thread.current[DeadBro::HttpInstrumentation::IN_FARADAY_KEY] ||
                (req_url && (req_url.include?("localhost:3100/apm/v1/metrics") || DeadBro::HttpInstrumentation.staging_request?(req_url)))

              unless skip_instrumentation
                payload = {
                  library: "typhoeus",
                  method: (respond_to?(:options) && options[:method]) ? options[:method].to_s.upcase : nil,
                  url: DeadBro::HttpInstrumentation.safe_url(req_url),
                  status: response && response.code,
                  duration_ms: duration_ms
                }
                parent_id = DeadBro::SpanTracker.current_id
                payload[:parent_id] = parent_id if parent_id
                if Thread.current[THREAD_LOCAL_KEY] && DeadBro::HttpInstrumentation.should_continue_tracking?
                  Thread.current[THREAD_LOCAL_KEY] << payload
                end
              end
            rescue *DeadBro::CONTAINED_ERRORS
            end
          end
        end
      end

      ::Typhoeus::Request.prepend(mod) unless ::Typhoeus::Request.ancestors.include?(mod)
    rescue
    end

    def self.install_faraday!(client)
      return unless defined?(::Faraday)

      unless defined?(::DeadBro::FaradayMiddleware)
        middleware_klass = Class.new(::Faraday::Middleware) do
          def call(env)
            start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            wall_start = Time.now
            response = nil
            error = nil
            # A request this middleware leaves out (below) is left to the
            # adapter's own Net::HTTP or Typhoeus hook, as before.
            records = DeadBro::HttpInstrumentation.faraday_records?(env)
            in_faraday = Thread.current[DeadBro::HttpInstrumentation::IN_FARADAY_KEY]
            Thread.current[DeadBro::HttpInstrumentation::IN_FARADAY_KEY] = true if records
            begin
              response = @app.call(env)
            rescue => e
              error = e
              raise
            ensure
              Thread.current[DeadBro::HttpInstrumentation::IN_FARADAY_KEY] = in_faraday
              finish_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              duration_ms = ((finish_time - start_time) * 1000.0).round(2)
              begin
                url = env.url
                host = url.host.to_s
                port = url.port
                url_str = url.to_s

                is_es_host = DeadBro::HttpInstrumentation.elasticsearch_host?(host, port)

                tracking_start = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
                start_offset_ms = tracking_start ? ((wall_start - tracking_start) * 1000.0).round(2) : nil

                if is_es_host
                  if Thread.current[DeadBro::ElasticsearchSubscriber::THREAD_LOCAL_KEY]
                    DeadBro::ElasticsearchSubscriber.record(
                      method: env.method.to_s.upcase,
                      path: url.path,
                      status: response&.status,
                      duration_ms: duration_ms,
                      start_offset_ms: start_offset_ms
                    )
                  end
                elsif records
                  lib = DeadBro::HttpInstrumentation.typesense_host?(host, port) ? "typesense" : "faraday"
                  payload = {
                    library: lib,
                    method: env.method.to_s.upcase,
                    url: DeadBro::HttpInstrumentation.safe_url(url_str),
                    host: host,
                    path: url.path,
                    status: response&.status,
                    duration_ms: duration_ms,
                    start_offset_ms: start_offset_ms,
                    exception: error&.class&.name
                  }
                  parent_id = DeadBro::SpanTracker.current_id
                  payload[:parent_id] = parent_id if parent_id
                  key = DeadBro::HttpInstrumentation::THREAD_LOCAL_KEY
                  if Thread.current[key] && DeadBro::HttpInstrumentation.should_continue_tracking?
                    Thread.current[key] << payload
                  end
                end
              rescue *DeadBro::CONTAINED_ERRORS
              end
            end
          end
        end
        ::DeadBro.const_set(:FaradayMiddleware, middleware_klass)
      end

      unless defined?(::DeadBro::FaradayInstrumentation)
        instrumentation_mod = Module.new do
          define_method(:initialize) do |url = nil, options = {}, &block|
            super(url, options, &block)
            unless builder.handlers.map(&:klass).include?(::DeadBro::FaradayMiddleware)
              builder.use(::DeadBro::FaradayMiddleware)
            end
          rescue
          end
        end
        ::DeadBro.const_set(:FaradayInstrumentation, instrumentation_mod)
      end

      ::Faraday::Connection.prepend(::DeadBro::FaradayInstrumentation) unless ::Faraday::Connection.ancestors.include?(::DeadBro::FaradayInstrumentation)
    rescue
    end

    # Scheme, host and port of STAGING_ENDPOINT (e.g. "https://staging.example.com"),
    # or nil when it is unset or unusable. A value without a scheme gets https://;
    # any path is dropped. Cached per value, since every outgoing request asks.
    def self.staging_origin
      raw = ENV["STAGING_ENDPOINT"].to_s.strip
      cached = @staging_origin_cache
      return cached[1] if cached && cached[0] == raw

      origin = parse_staging_origin(raw)
      @staging_origin_cache = [raw, origin]
      origin
    end

    def self.parse_staging_origin(raw)
      if raw.empty?
        unless ENV["USE_STAGING_ENDPOINT"].to_s.empty?
          staging_warning("USE_STAGING_ENDPOINT is no longer read; set STAGING_ENDPOINT to the staging URL. Sending to production.")
        end
        return
      end

      uri = URI.parse(raw.match?(%r{\A[a-z][a-z0-9+.-]*://}i) ? raw : "https://#{raw}")
      unless uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?
        staging_warning("STAGING_ENDPOINT #{raw.inspect} is not an http(s) URL. Sending to production.")
        return
      end

      port = (uri.port == uri.default_port) ? "" : ":#{uri.port}"
      "#{uri.scheme}://#{uri.host}#{port}"
    rescue URI::InvalidURIError
      staging_warning("STAGING_ENDPOINT #{raw.inspect} is not a valid URL. Sending to production.")
      nil
    end

    def self.staging_warning(message)
      DeadBro.logger.warn("[DeadBro] #{message}")
    rescue
    end

    # Whether the URL goes to the STAGING_ENDPOINT host.
    def self.staging_request?(url_str)
      origin = staging_origin
      return false if origin.nil? || url_str.nil?

      host = URI.parse(url_str.to_s).host
      !host.nil? && host.casecmp?(URI.parse(origin).host)
    rescue URI::InvalidURIError
      false
    end

    # Whether DeadBro's Faraday middleware records the request: everything but
    # localhost and DeadBro's own endpoint, Elasticsearch hosts always.
    def self.faraday_records?(env)
      url = env.url
      url_str = url.to_s
      elasticsearch_host?(url.host.to_s, url.port) || !(url_str.include?("localhost") || staging_request?(url_str))
    rescue *DeadBro::CONTAINED_ERRORS
      false
    end

    # A request's URL as it is recorded: without credentials, and without the
    # secrets of its query string (see Subscriber.outgoing_url). nil for no URL.
    def self.safe_url(url)
      DeadBro::Subscriber.outgoing_url(url) unless url.nil?
    end

    def self.elasticsearch_host?(host, port)
      return false if host.nil?
      return true if port == 9200
      h = host.to_s
      h.end_with?(".elastic.co") || h.end_with?(".es.amazonaws.com") || h.include?("elasticsearch")
    end

    def self.typesense_host?(host, port)
      return false if host.nil?
      port == 8108 || host.to_s.end_with?(".typesense.io")
    end

    def self.should_continue_tracking?
      events = Thread.current[THREAD_LOCAL_KEY]
      return false unless events

      return false if events.length >= DeadBro::SuperSample.limit(MAX_TRACKED_EVENTS)

      start_time = Thread.current[DeadBro::TRACKING_START_TIME_KEY]
      if start_time
        elapsed_seconds = Time.now - start_time
        return false if elapsed_seconds >= DeadBro::MAX_TRACKING_DURATION_SECONDS
      end

      true
    end
  end
end
