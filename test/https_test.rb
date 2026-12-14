# frozen_string_literal: true

require_relative "test_helper"

class HTTPSTest < Minitest::Test
  include HTTPHelpers
  include Requests
  include Get
  include Limits
  include Compression
  include Head
  include WithBody
  include Multipart
  include Headers
  include ResponseBody
  include IO
  include Callbacks
  include Timeouts
  include Errors if RUBY_ENGINE == "ruby"
  include Resolvers if ENV.key?("HTTPX_RESOLVER_URI")
  include Coalescing if ENV.key?("HTTPBIN_COALESCING_HOST")
  # TODO: uncomment as soon as nghttpx supports altsvc for HTTP/2
  # include AltSvc if ENV.key?("HTTPBIN_ALTSVC_HOSTS")

  include Plugins::Proxy unless ENV.key?("HTTPX_NO_PROXY")
  include Plugins::Authentication
  include Plugins::OAuth
  include Plugins::FollowRedirects
  include Plugins::ContentDigest
  include Plugins::Cookies
  include Plugins::PushPromise if OpenSSL::SSL::SSLContext.method_defined?(:alpn_protocols)
  include Plugins::Retries
  include Plugins::Expect
  include Plugins::RateLimiter
  include Plugins::Persistent
  include Plugins::Stream
  include Plugins::StreamBidi
  include Plugins::AWSAuthentication
  include Plugins::Upgrade
  include Plugins::GRPC if RUBY_ENGINE == "ruby"
  include Plugins::Cache
  include Plugins::ResponseCache
  include Plugins::CircuitBreaker
  include Plugins::WebDav
  include Plugins::Brotli if RUBY_ENGINE == "ruby"
  include Plugins::SsrfFilter
  include Plugins::XML
  include Plugins::Tracing
  include Plugins::ServerSentEvents
  include Plugins::Hedging

  def test_ssl_session_resumption
    uri = build_uri("/get")
    HTTPX.with(ssl: { ssl_version: :TLSv1_2, alpn_protocols: %w[http1.1] }).plugin(SessionWithPool).wrap do |http|
      http.get(uri)
      conn1 = http.connections.last

      http.get(uri)
      conn2 = http.connections.last

      # because there's reconnection
      assert conn1 == conn2

      assert conn2.io.instance_variable_get(:@io).session_reused?
    end
  end unless RUBY_ENGINE == "jruby"

  def test_verbose_log
    log = StringIO.new
    uri = build_uri("/get")
    response = HTTPX.get(uri, debug: log, debug_level: 3)
    verify_status(response, 200)
    log_output = log.string
    # assert tls output
    assert log_output.include?("SSL connection using TLSv")
    assert log_output.include?("ALPN, server accepted to use h2")
    assert log_output.include?("Server certificate:")
    assert log_output.include?(" subject: ")
    assert log_output.include?(" start date: ")
    assert log_output.include?(" expire date: ")
    assert log_output.include?(" issuer: ")
    assert log_output.include?(" SSL certificate verify ok")

    # assert request headers
    assert log_output.include?("HEADER: :scheme: https")
    assert log_output.include?("HEADER: :method: GET")
    assert log_output.include?("HEADER: :path: ")
    assert log_output.include?("HEADER: :authority: ")
    assert log_output.include?("HEADER: accept: */*")
    # assert response headers
    assert log_output.include?("HEADER: :status: 200")
    assert log_output.include?("HEADER: content-type: ")
    assert log_output.include?("HEADER: content-length: ")
  end

  # HTTP/2-specific tests

  def test_http2_set_priority_params
    skip if defined?(RBS) # test would fail because :foo not a valid kwarg anyway

    uri = build_uri("/get")
    HTTPX.plugin(SessionWithPool).with(fallback_protocol: "h2") do |http|
      error_response = http.get(uri, http2_stream_options: { foo: "bar" })
      verify_error_response(error_response, ArgumentError)
      response = http.get(uri, http2_stream_options: { weight: 80 })
      verify_status(response, 200)
      assert http.connection_count == 1
      conn = http.connections.first
      assert conn.parser.is_a?(HTTPX::Connection::HTTP2)
      request = response.request
      stream = request.stream
      assert stream.weight == 80
    end
  end

  {
    http1: { uri: "https://#{AWSS_URI}", ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE, alpn_protocols: %w[http/1.1] } },
    http2: {},
  }.each do |proto, proto_options|
    define_method :"test_multiple_get_max_requests_#{proto}" do
      uri = proto_options.delete(:uri) || URI(build_uri("/"))
      options = { max_requests: 2, **proto_options }

      HTTPX.plugin(SessionWithPool).with(options).wrap do |http|
        response1, response2, response3 = http.get(uri, uri, uri)
        verify_status(response1, 200)
        verify_status(response2, 200)
        verify_status(response3, 200)
        connection_count = http.connection_count
        assert connection_count == 2, "expected to have 2 connections, instead have #{connection_count}"
        http.connections.tally(&:family).each_value do |count|
          assert count == 1, "expected connection to have been reused on exhaustion"
        end

        # ssl session ought to be reused
        conn = http.connections.first
        assert conn.io.instance_variable_get(:@io).session_reused? unless RUBY_ENGINE == "jruby"
      end
    end
  end

  def test_http2_retry_unprocessed_requests_on_goaway
    start_test_servlet(CloseAfterXRequests) do |server|
      HTTPX.plugin(SessionWithPool).with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        responses = http.get(uri, uri, uri)
        assert responses.size == 3
        responses.each do |response|
          verify_status(response, 200)
        end
        connection_count = http.connection_count
        # the test server does not support pipelining
        assert connection_count == 3, "expected to have 3 connections, instead have #{connection_count}"
      end
    end
  end

  def test_http2_raise_goaway_if_no_stream_handled
    start_test_servlet(CloseAfterXRequests, requests_to_process: 0) do |server|
      HTTPX.plugin(SessionWithPool).with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        responses = http.get(uri, uri, uri)
        assert responses.size == 3
        responses.each do |response|
          verify_error_response(response, HTTPX::Connection::HTTP2::GoawayError)
        end
        connection_count = http.connection_count
        # unprocessed requests are resent once on a new connection, before raising.
        assert connection_count == 2, "expected to have 2 connections, instead have #{connection_count}"
      end
    end
  end

  def test_http2_on_goaway_retry_with_no_stream_processed
    start_test_servlet(RefuseAllStreamsServer) do |server|
      HTTPX.with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        responses = http.get(uri, uri, uri)
        responses.each do |response|
          verify_status(response, 200)
        end
        # the POST was not processed by the peer, so it's safe to resend.
        response = http.post(uri, body: "data")
        verify_status(response, 200)
        assert server.connections == 2, "expected 2 connections, instead got #{server.connections}"
      end
    end
  end

  def test_http2_on_goaway_retry_once_with_no_stream_processed_else_escalate
    start_test_servlet(RefuseAllStreamsServer, refusals: 2) do |server|
      HTTPX.with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        response = http.get(uri)
        verify_error_response(response, HTTPX::Connection::HTTP2::GoawayError)
        assert server.connections == 2, "expected 2 connections, instead got #{server.connections}"
      end
    end
  end

  def test_http2_on_goaway_do_not_retry_first_stream_with_error_and_no_stream_processed
    start_test_servlet(RefuseAllStreamsServer, error: :enhance_your_calm) do |server|
      HTTPX.with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        responses = http.get(uri, uri, uri)
        verify_error_response(responses[0], HTTPX::Connection::HTTP2::GoawayError)
        verify_status(responses[1], 200)
        verify_status(responses[2], 200)
        assert server.connections == 2, "expected 2 connections, instead got #{server.connections}"
      end
    end
  end

  def test_http2_uncoalesce_on_misdirected
    uri = build_uri("/status/421")
    HTTPX.plugin(SessionWithPool).wrap do |http|
      response = http.get(uri)
      verify_status(response, 421)
      connection_count = http.connection_count
      assert connection_count == 2, "expected to have 2 connections, instead have #{connection_count}"
      assert response.version == "1.1", "request should have been retried with HTTP/1.1"
    end

    start_test_servlet(MisdirectedServer) do |server|
      HTTPX.plugin(SessionWithPool).with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        response = http.get(uri)
        verify_status(response, 200)
        assert response.version == "1.1", "request should have been retried with HTTP/1.1"
        connection_count = http.connection_count
        assert connection_count == 2, "expected to have 2 connections, instead have #{connection_count}"
      end
    end
  end

  def test_http2_uncoalesce_on_misdirected_multi_request
    start_test_servlet(MisdirectedServer) do |server|
      HTTPX.plugin(SessionWithPool).with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        responses = http.get(uri, uri, uri)
        assert responses.size == 3
        responses.each do |response|
          verify_status(response, 200)
          assert response.version == "1.1", "request should have been retried with HTTP/1.1"
        end
        connection_count = http.connection_count
        # the test server does not support pipelining
        assert connection_count == 4, "expected to have 4 connections, instead have #{connection_count}"
      end
    end
  end

  def test_http2_settings_timeout
    uri = build_uri("/get")
    HTTPX.plugin(SessionWithPool).plugin(SessionWithFrameDelay).wrap do |http|
      response = http.get(uri)
      verify_error_response(response, /settings_timeout/)
    end
  end unless RUBY_ENGINE == "jruby"

  def test_http2_request_trailers
    uri = build_uri("/post")
    log = StringIO.new

    HTTPX.wrap do |http|
      total_time = start_time = nil
      trailered = false
      request = http.build_request("POST", uri, body: %w[this is chunked], debug: log, debug_level: 3)
      request.on(:headers) do |_written_request|
        start_time = HTTPX::Utils.now
      end
      request.on(:trailers) do |written_request|
        total_time = HTTPX::Utils.elapsed_time(start_time)
        written_request.trailers["x-time-spent"] = total_time
        trailered = true
      end
      response = http.request(request)
      verify_status(response, 200)
      body = json_body(response)
      # verify_header(body["headers"], "x-time-spent", total_time.to_s)
      assert body.key?("data")
      assert trailered, "trailer callback wasn't called"

      # assert response headers
      log_output = log.string
      assert log_output.include?("HEADER: x-time-spent: #{total_time}")
    end
  end

  def test_http2_client_sends_settings_timeout
    start_test_servlet(SettingsTimeoutServer) do |server|
      uri = "#{server.origin}/"
      http = HTTPX.plugin(SessionWithPool).with(timeout: { settings_timeout: 1 }, ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE })
      response = http.get(uri)
      verify_error_response(response, HTTPX::SettingsTimeoutError)

      Thread.pass
      sleep(0.2) until server.empty?
      last_frame = server.frames.last
      assert last_frame[:error] == :settings_timeout, "expecting the last frame error to carry a settings timeout: (#{last_frame.inspect})"
    end
  end

  def test_http2_client_goaway_with_no_response
    start_test_servlet(KeepAlivePongThenGoawayServer) do |server|
      uri = "#{server.origin}/"
      HTTPX.plugin(SessionWithPool).with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }) do |http|
        response = http.get(uri)
        verify_status(response, 200)
        response = http.get(uri)
        verify_error_response(response, HTTPX::Connection::HTTP2::GoawayError)
      end
    end
  end

  def test_http2_read_with_streams_open
    log = []

    log_inspector_plugin = Module.new
    http2_log_inspector_methods = Module.new

    http2_log_inspector_methods.define_method(:interests) do
      super().tap do |ints|
        log << { interests: ints, streams: @streams.size, pending: @pending.size, buffer_empty: @buffer.empty?,
                 drains_empty: @drains.empty?, awaiting_response: @streams.any? { |r, _| !r.can_buffer? },
                 can_buffer_pending: can_buffer_pending_requests? }
      end
    end
    log_inspector_plugin.const_set(:HTTP2Methods, http2_log_inspector_methods)

    start_test_servlet(SingleStreamAtATimeServer) do |server|
      HTTPX.plugin(log_inspector_plugin).with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }).wrap do |http|
        uri = "#{server.origin}/"
        # 1: pass HTTP/2 handshake
        response = http.get(uri)
        verify_status(response, 200)

        # 2: burst more requests than the server allows concurrently. some will be
        # dispatched (get a stream), the rest lands in the pending queue
        responses = http.get(uri, uri, uri)
        responses.each { |response| verify_status(response, 200) }
      end
    end

    overlapping_ticks = log.select { |entry| entry[:streams].positive? && entry[:pending].positive? }

    refute_empty overlapping_ticks,
                 "expected parser to at some point be waiting for streams while having pending requests" \
                 "(#interests was called #{log.size} times)\n#{log.join("\n\t")}"

    starved_ticks = overlapping_ticks.select { |entry| !%i[r rw].include?(entry[:interests]) && entry[:awaiting_response] }

    assert_empty starved_ticks,
                 "connection was at some point not reading while streams awaited a response\n#{log.join("\n\t")}"
  end

  def test_http2_burst_of_requests_overflowing_write_buffer
    start_test_servlet(TestHTTP2Server) do |server|
      # trick to avoid HPACK header compression that would reduce the number of packets.
      uris = Array.new(50) { |i| "#{server.origin}/#{i}/#{"a" * 500}" }

      HTTPX.with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }, timeout: { request_timeout: 10 }).wrap do |http|
        responses = http.get(*uris)
        responses.each { |response| verify_status(response, 200) }
      end
    end
  end

  def test_ssl_wrong_hostname
    uri = build_uri("/get")
    response = HTTPX.with(ssl: { hostname: "great-gatsby.com" }).get(uri)
    verify_error_response(response, /certificate verify failed|does not match the server certificate/)
  end

  def test_https_request_with_ip_not_set_sni
    # # server conf
    ca_store = OpenSSL::X509::Store.new
    ca_store.set_default_paths
    ca_store.add_file(File.join(ByIpCertServer::CERTS_DIR, "ca-bundle.crt"))

    start_test_servlet(ByIpCertServer) do |server|
      uri = "#{server.origin}/"
      HTTPX.plugin(SessionWithPool).with(ssl: { cert_store: ca_store }) do |http|
        response = http.get(uri)
        verify_status(response, 200)
      end
    end
  end

  def test_https_request_with_ip_reconnect_succeeds
    start_test_servlet(ByIpCertServer) do |server|
      uri = "#{server.origin}/"
      HTTPX.plugin(SessionWithPool).with(ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE }) do |http|
        2.times do
          response = http.get(uri)
          verify_status(response, 200)
        end
        conns = http.connections
        assert conns.size == 1
      end
    end
  end

  private

  def scheme
    "https://"
  end
end
