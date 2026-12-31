# frozen_string_literal: true

module Requests
  module Plugins
    module Retries
      def test_plugin_retries
        no_retries_session = HTTPX.plugin(RequestInspector).with(timeout: { request_timeout: 3 })
        no_retries_response = no_retries_session.get(build_uri("/delay/10"))
        verify_error_response(no_retries_response)
        assert no_retries_session.calls.zero?, "expected request to be retried 1 time (was #{no_retries_session.calls})"
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries)
                          .with(timeout: { request_timeout: 3 })
        retries_response = retries_session.get(build_uri("/delay/10"))
        verify_error_response(retries_response)
        assert retries_session.calls == 3, "expected request to be retried 3 times (was #{retries_session.calls})"
      end

      def test_plugin_retries_total_request_timeout_across_attempts
        uri = build_uri("/delay/10")
        session = HTTPX.plugin(RequestInspector)
                       .plugin(:retries, max_retries: 3)
                       .with(timeout: { total_request_timeout: 8, read_timeout: 5 })
        response = session.get(uri)
        verify_error_response(response, HTTPX::TotalRequestTimeoutError)
        assert session.total_responses.size == 2
      end

      def test_plugin_retries_total_request_timeout_across_attempts_with_timeout_connecting
        start_connect_timeout_tcp_server do |authority|
          uri = build_uri("/", origin(authority))
          session = HTTPX.plugin(RequestInspector)
                         .plugin(:retries, max_retries: 3)
                         .with(timeout: { total_request_timeout: 2, connect_timeout: 1.5 })
          response = session.get(uri)
          verify_error_response(response, HTTPX::TotalRequestTimeoutError)
          assert session.total_responses.size < 3, "should have returned without using all attempts"
        end
      end

      def test_plugin_retries_change_requests
        check_error = ->(response) { response.is_a?(HTTPX::ErrorResponse) || response.status == 405 }
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries, retry_on: check_error) # because CI
                          .with(timeout: { request_timeout: 3 })

        retries_response = retries_session.post(build_uri("/delay/10"), body: ["a" * 1024])
        assert check_error[retries_response]
        assert retries_session.calls.zero?, "expected request to be built 0 times (was #{retries_session.calls})"

        retries_session.reset

        retries_response = retries_session.post(build_uri("/delay/10"), body: ["a" * 1024], retry_change_requests: true)
        assert check_error[retries_response]
        assert retries_session.calls == 3, "expected request to be retried 3 times (was #{retries_session.calls})"
      end

      def test_plugin_retries_multi_request
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries)
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(1)

        uri = build_uri("/delay/10")
        expected = 6 # each request should retry once and fail after 3 seconds

        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        responses = retries_session.get(uri, uri, uri)
        actual = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

        assert responses.size == 3
        responses.each do |response|
          verify_error_response(response)
          # we're comparing against max-retries + 1, because the calls increment will happen
          # also in the last call, where the request is not going to be retried.
        end
        assert retries_session.calls == 5, "expected each request to be retried 2 times (was #{retries_session.calls})"

        assert_in_delta expected, actual, 2, "expected to have executed in #{expected} secs (actual: #{actual} secs)"
      end

      def test_plugin_retries_max_retries
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries)
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(2)
        retries_response = retries_session.get(build_uri("/delay/10"))

        verify_error_response(retries_response)
        # we're comparing against max-retries + 1, because the calls increment will happen
        # also in the last call, where the request is not going to be retried.
        assert retries_session.calls == 2, "expected request to be retried 2 times (was #{retries_session.calls})"
      end

      def test_plugin_retries_retry_on
        retry_callback = lambda do |response|
          response.is_a?(HTTPX::Response) && response.status == 400
        end

        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries, retry_on: retry_callback)
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(2)

        retries_response = retries_session.get(build_uri("/status/400"))
        verify_status(retries_response, 400)
        assert retries_session.calls == 2, "expected request to be retried for 400 status code (it was, #{retries_session.calls} times)"
        retries_session.reset

        retries_response = retries_session.get(build_uri("/status/401"))
        verify_status(retries_response, 401)
        assert retries_session.calls.zero?,
               "expected request not to be retried for 401 status code (it was, #{retries_session.calls} times)"
        retries_session.reset

        retries_response = retries_session.get(build_uri("/delay/10"))
        verify_error_response(retries_response)
        assert retries_session.calls == 2,
               "expected request to still be retried for regular socket errors (it was, #{retries_session.calls} times)"
      end

      def test_plugin_retries_retry_after
        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries, retry_after: 2)
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(1)
        retries_response = retries_session.get(build_uri("/delay/10"))
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        total_time = after_time - before_time

        verify_error_response(retries_response, HTTPX::RequestTimeoutError)
        verify_execution_delta(3 + 2 + 3, total_time, 1)
      end

      def test_plugin_retries_retry_after_with_jitter
        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries, retry_after: 2, retry_jitter: ->(_) { 1 })
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(1)
        retries_response = retries_session.get(build_uri("/delay/10"))
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        total_time = after_time - before_time

        verify_error_response(retries_response, HTTPX::RequestTimeoutError)
        verify_execution_delta(3 + 2 + 1 + 3, total_time, 1)
      end

      def test_plugin_retries_retry_after_exponential
        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries, retry_after: :exponential_backoff)
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(2)
        retries_response = retries_session.get(build_uri("/delay/10"))
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        total_time = after_time - before_time

        verify_error_response(retries_response, HTTPX::RequestTimeoutError)
        verify_execution_delta(3 + 3 + 2 + 3 + 4, total_time, 1)
      end

      def test_plugin_retries_retry_after_polynomial
        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries, retry_after: :polynomial_backoff)
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(2)
        retries_response = retries_session.get(build_uri("/delay/10"))
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        total_time = after_time - before_time

        verify_error_response(retries_response, HTTPX::RequestTimeoutError)
        verify_execution_delta(3 + 3 + 1 + 3 + 1, total_time, 1)
      end

      def test_plugin_retries_retry_after_callable
        retries = 0
        exponential = ->(*) { (retries += 1) * 2 }
        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(:retries, retry_after: exponential)
                          .with(timeout: { request_timeout: 3 })
                          .max_retries(2)
        retries_response = retries_session.get(build_uri("/delay/10"))
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        total_time = after_time - before_time

        verify_error_response(retries_response, HTTPX::RequestTimeoutError)
        verify_execution_delta(3 + 2 + 3 + 4 + 3, total_time, 1)
      end

      def test_plugin_retries_resumable
        resumable_uri = build_uri("/range/200?chunk_size=100")
        full_payload = HTTPX.get(resumable_uri).raise_for_status.to_s

        retries_session = HTTPX
                          .plugin(RequestInspector)
                          .plugin(RequestFailAfter100Bytes)
                          .plugin(:retries)
                          .max_retries(2)
                          .with(retry_on: ->(res) {
                            res.error && res.error.message == "over 100 bytes"
                          }, window_size: 50, buffer_size: 50, http2_settings: { settings_initial_window_size: 100 })
        retries_response = retries_session.get(resumable_uri)
        verify_status(retries_response, 200)
        assert retries_response.to_s == full_payload

        total_responses = retries_session.total_responses
        assert total_responses.size == 2
        total_requests = total_responses.map { |res| res.instance_variable_get(:@request) }

        assert total_requests.uniq.size == 1
        request = total_requests.first
        assert request.headers.key?("range")
        assert request.headers["range"].match(/bytes=\d+-/)
      end

      # safety-check test only check if request is successfully rewinded
      def test_plugin_retries_multipart_file_post
        check_error = lambda { |response|
          (response.is_a?(HTTPX::ErrorResponse) && response.error.is_a?(HTTPX::TimeoutError)) || response.status == 405
        }
        uri = build_uri("/delay/4")
        retries_session = HTTPX.plugin(RequestInspector)
                               .plugin(:retries, max_retries: 1, retry_on: check_error) # because CI...
                               .with_timeout(request_timeout: 2)
        retries_response = retries_session.post(uri, retry_change_requests: true, form: { image: File.new(fixture_file_path) })
        assert check_error[retries_response], "expected #{retries_response} to be an error response"
        assert retries_session.calls == 1, "expected request to be retried 1 time (was #{retries_session.calls})"
      end

      def test_plugin_retries_multipart_tempfile_post
        check_error = lambda { |response|
          (response.is_a?(HTTPX::ErrorResponse) && response.error.is_a?(HTTPX::TimeoutError)) || response.status == 405
        }
        uri = build_uri("/delay/4")
        retries_session = HTTPX.plugin(RequestInspector)
                               .plugin(:retries, max_retries: 1, retry_on: check_error) # because CI...
                               .with_timeout(request_timeout: 2)

        retries_response = nil
        Tempfile.open do |file|
          retries_response = retries_session.post(uri, retry_change_requests: true, form: { image: file })
        end
        assert check_error[retries_response], "expected #{retries_response} to be an error response"
        assert retries_session.calls == 1, "expected request to be retried 1 time (was #{retries_session.calls})"
      end

      def test_plugin_retries_query_can_be_retried
        check_error = ->(response) { response.is_a?(HTTPX::Response) && response.status == 501 }
        # nghttpx (which fronts httpbin) rejects QUERY requests over HTTP/2 with a 501.
        retries_session = HTTPX.plugin(RequestInspector)
                               .plugin(:retries, retry_on: check_error)
                               .with(ssl: { alpn_protocols: %w[http/1.1] })
        retries_response = retries_session.query(build_uri("/status/501"), json: { "q" => "this is a test" })
        verify_status(retries_response, 501)
        assert retries_session.calls == 3, "expected request to be retried 3 times (was #{retries_session.calls})"
      end

      module RequestFailAfter100Bytes
        class BiggerThan100Bytes < HTTPX::Error; end

        module ResponseBodyMethods
          def initialize(*)
            super
            @failed = false
          end

          def write(chunk)
            val = super

            # fails once: the body is reused when the response is resumed, which may still be within range
            # depending on the size of the chunks the server sends.
            if !@failed && (100..199).cover?(@length)
              @failed = true
              raise(BiggerThan100Bytes, "over 100 bytes")
            end

            val
          end
        end
      end
    end
  end
end
