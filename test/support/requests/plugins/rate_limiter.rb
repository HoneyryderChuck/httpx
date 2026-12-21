# frozen_string_literal: true

module Requests
  module Plugins
    module RateLimiter
      def test_plugin_rate_limiter_429
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429)
                                    .plugin(:rate_limiter)

        uri = build_uri("/get")

        rate_limiter_session.get(uri)

        verify_rated_responses(rate_limiter_session, 429)
      end

      def test_plugin_rate_limiter_503
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 503)
                                    .plugin(:rate_limiter)

        uri = build_uri("/get")

        rate_limiter_session.get(uri)

        verify_rated_responses(rate_limiter_session, 503)
      end

      def test_plugin_rate_limiter_retries_error_response
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(:rate_limiter, max_retries: 1)
                                    .with(timeout: { request_timeout: 1 })

        uri = build_uri("/delay/10")

        # errors remain retried as per the retries plugin rules.
        response = rate_limiter_session.get(uri)
        verify_error_response(response, HTTPX::RequestTimeoutError)
        assert rate_limiter_session.calls == 1, "expected the request to have been retried once"
      end

      def test_plugin_rate_limiter_retry_after_integer
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429, mock_headers: { "retry-after" => "2" })
                                    .plugin(:rate_limiter)

        uri = build_uri("/get")

        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        rate_limiter_session.get(uri)
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)

        verify_rated_responses(rate_limiter_session, 429)

        total_time = after_time - before_time
        verify_execution_delta(2, total_time, 1)
      end

      def test_plugin_rate_limiter_retry_after_date
        retry_after = (Time.now + 3).httpdate
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429, mock_headers: { "retry-after" => retry_after })
                                    .plugin(:rate_limiter)

        uri = build_uri("/get")

        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        rate_limiter_session.get(uri)
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)

        verify_rated_responses(rate_limiter_session, 429)
        total_time = after_time - before_time
        verify_execution_delta(2, total_time, 1)
      end

      def test_plugin_rate_limiter_429_sent_change_request
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429)
                                    .plugin(:rate_limiter)

        response = rate_limiter_session.post(build_uri("/post"), json: { a: 1 })

        verify_status(response, 429)
        assert rate_limiter_session.total_responses.size == 1
      end

      def test_plugin_rate_limiter_max_retry_after
        uri = build_uri("/get")

        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429, mock_headers: { "retry-after" => "10" })
                                    .plugin(:rate_limiter, max_retry_after: 2)

        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        response = rate_limiter_session.get(uri)
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - before_time

        verify_status(response, 429)
        assert rate_limiter_session.total_responses.size == 1, "expected no retry"
        assert elapsed < 10

        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429, mock_headers: { "retry-after" => "1" })
                                    .plugin(:rate_limiter, max_retry_after: 2)

        rate_limiter_session.get(uri)

        verify_rated_responses(rate_limiter_session, 429)
      end

      def test_plugin_rate_limiter_retry_after_invalid
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429, mock_headers: { "retry-after" => "soon" })
                                    .plugin(:rate_limiter)

        uri = build_uri("/get")

        # an invalid value is ignored, rather than failing the request.
        rate_limiter_session.get(uri)

        verify_rated_responses(rate_limiter_session, 429)
      end

      def test_plugin_rate_limiter_http_status_codes
        uri = build_uri("/get")

        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 409)
                                    .plugin(:rate_limiter, rate_limit_http_status_codes: [409])

        rate_limiter_session.get(uri)

        verify_rated_responses(rate_limiter_session, 409)

        # replaces the defaults.
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 429)
                                    .plugin(:rate_limiter, rate_limit_http_status_codes: [409])

        response = rate_limiter_session.get(uri)

        verify_status(response, 429)
        assert rate_limiter_session.total_responses.size == 1, "expected no retry"
      end

      def test_plugin_rate_limiter_http_status_codes_per_request
        rate_limiter_session = HTTPX.plugin(RequestInspector)
                                    .plugin(SessionWithMockResponse, mock_status: 409)
                                    .plugin(:rate_limiter, rate_limit_http_status_codes: [])

        rate_limiter_session.get(build_uri("/get"), rate_limit_http_status_codes: [409])

        verify_rated_responses(rate_limiter_session, 409)
      end

      def test_plugin_rate_limiter_http_status_codes_invalid
        assert_raises(ArgumentError) { HTTPX.plugin(:rate_limiter, rate_limit_http_status_codes: ["four"]) }
      end

      private

      def verify_rated_responses(session, rated_status)
        assert session.total_responses.size == 2, "expected 2 responses(was #{session.total_responses.size})"
        rated_response, response = session.total_responses
        verify_status(rated_response, rated_status)
        verify_status(response, 200)
      end
    end
  end
end
