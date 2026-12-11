# frozen_string_literal: true

module Requests
  module Plugins
    module StreamBidi
      include FiberSchedulerTestHelpers

      def test_plugin_stream_bidi
        uri = build_uri("/get")
        session = HTTPX.plugin(:stream_bidi)
        response = session.get(uri)
        verify_status(response, 200)
      end

      def test_plugin_stream_bidi_does_not_support_non_body_request
        uri = build_uri("/post")
        session = HTTPX.plugin(:stream_bidi)
        assert_raises(HTTPX::Error) do
          session.build_request("POST", uri, json: { foo: "bar" }, stream: true)
        end
      end

      def test_plugin_stream_bidi_persistent_session_close
        session = HTTPX.with(persistent: true).plugin(:stream_bidi)
        session.close # should not raise NoMethodError: undefined method `inflight?' for Signal
      end

      def test_plugin_stream_bidi_each
        start_test_servlet(Bidi, tls: false) do |server|
          uri = "#{server.origin}/"

          start_msg = "{\"message\":\"started\"}\n"
          pong_msg = "{\"message\":\"pong\"}\n"

          session = HTTPX.plugin(:stream_bidi)
          request = session.build_request(
            "POST",
            uri,
            headers: { "content-type" => "application/x-ndjson" },
            body: [start_msg],
            stream: true
          )

          response = session.request(request)
          chunks = []
          response.each.each_with_index do |chunk, idx| # rubocop:disable Style/RedundantEach
            if idx < 4
              request << pong_msg
            else
              request.close
            end
            chunks << chunk
          end
          assert chunks.size == 5, "all the lines should have been yielded"
        end
      end

      def test_plugin_stream_bidi_buffer_data_from_separate_thread
        start_test_servlet(Bidi, tls: false) do |server|
          uri = "#{server.origin}/"
          q = Queue.new

          start_msg = "{\"message\":\"started\"}\n"
          pong_msg = "{\"message\":\"pong\"}\n"

          session = HTTPX.plugin(:stream_bidi)
          request = session.build_request(
            "POST",
            uri,
            headers: { "content-type" => "application/x-ndjson" },
            body: [start_msg],
            stream: true
          )

          response = session.request(request)

          th = Thread.start do
            4.times do
              msg = q.pop
              request << msg
            end
            request.close
          end

          chunks = []
          response.each.each_with_index do |chunk, _idx| # rubocop:disable Style/RedundantEach
            chunks << chunk
            q << pong_msg
          end

          th.join

          assert chunks.size == 5, "all the lines should have been yielded"
        end
      end

      def test_plugin_stream_bidi_reuse_persistent_connection_across_threads
        start_test_servlet(Bidi, tls: false) do |server|
          uri = "#{server.origin}/"

          start_msg = "{\"message\":\"started\"}\n"
          pong_msg = "{\"message\":\"pong\"}\n"

          # Create persistent session (connection will be reused across threads)
          session = HTTPX.plugin(:stream_bidi)

          begin
            # Thread A: First request (creates the connection)
            thread_a_chunks = []
            thread_a = Thread.start do
              request = session.build_request(
                "POST",
                uri,
                headers: { "content-type" => "application/x-ndjson" },
                body: [start_msg],
                stream: true
              )
              response = session.request(request)
              response.each.each_with_index do |chunk, idx| # rubocop:disable Style/RedundantEach
                if idx < 4
                  request << pong_msg
                else
                  request.close
                end
                thread_a_chunks << chunk
              end
            end
            thread_a.join

            thread_b_chunks = []
            thread_b = Thread.start do
              request = session.build_request(
                "POST",
                uri,
                headers: { "content-type" => "application/x-ndjson" },
                body: [start_msg],
                stream: true
              )
              response = session.request(request)
              response.each.each_with_index do |chunk, idx| # rubocop:disable Style/RedundantEach
                if idx < 4
                  request << pong_msg
                else
                  request.close
                end
                thread_b_chunks << chunk
              end
            end
            thread_b.join

            # Both requests should succeed
            assert thread_a_chunks.size == 5, "thread A should receive all chunks"
            assert thread_b_chunks.size == 5, "thread B should receive all chunks"
          ensure
            session.close
          end
        end
      end

      def test_plugin_stream_bidi_retry_after_headers_sent
        start_test_servlet(BidiFailOnce, tls: false) do |server|
          uri = "#{server.origin}/"

          start_msg = "{\"message\":\"started\"}\n"

          # Use both stream_bidi and retries plugins
          # retry_change_requests: true because POST is not idempotent
          session = HTTPX.plugin(:stream_bidi)
                         .plugin(:retries, retry_change_requests: true, max_retries: 2)

          request = session.build_request(
            "POST",
            uri,
            headers: { "content-type" => "application/x-ndjson" },
            body: [start_msg],
            stream: true
          )

          # Close the request immediately - we just want to test that
          # the retry doesn't crash due to @headers_sent not being reset
          request.close

          response = session.request(request)

          # If the bug exists (headers_sent not reset), this will raise
          # HTTP2::Error::InternalError or cause a deadlock
          # With the fix, the response should be a valid StreamResponse
          refute response.is_a?(HTTPX::ErrorResponse),
                 "expected successful response after retry, got #{response.class}: #{response.error if response.respond_to?(:error)}"
          verify_status(response, 200)
        end
      end

      # Tests that stream_bidi + retries works correctly when user continues
      # to write data after a retry is triggered. This specifically tests
      # the callback leak fix where stale :body callbacks from previous
      # connection attempts could cause protocol errors.
      def test_plugin_stream_bidi_retry_with_ongoing_writes
        start_test_servlet(BidiFailAfterData, tls: false) do |server|
          uri = "#{server.origin}/"

          start_msg = "{\"message\":\"started\"}\n"

          session = HTTPX.plugin(:stream_bidi)
                         .plugin(:retries, retry_change_requests: true, max_retries: 2)
                         .with(timeout: { write_timeout: 3 })

          request = session.build_request(
            "POST",
            uri,
            headers: { "content-type" => "application/x-ndjson" },
            body: [start_msg],
            stream: true
          )

          response = session.request(request)

          # Read response in a separate thread while we continue writing
          chunks = []
          error = nil
          reader = Thread.start do
            response.each do |chunk|
              chunks << chunk
            end
          rescue StandardError => e
            error = e
          end

          # Continue writing data - this is where the callback leak bug manifests
          # Without the fix, stale callbacks fire and cause protocol_error
          3.times do |i|
            request << "{\"message\":\"update_#{i}\"}\n"
            sleep 0.05
          end

          request.close
          reader.join

          refute error, "expected no error during response reading, got: #{error}"
          refute response.is_a?(HTTPX::ErrorResponse), "expected successful response after retry"
        end
      end

      # Tests that stream_bidi + retries correctly handles the case where
      # user writes data from a separate thread while a retry happens.
      def test_plugin_stream_bidi_retry_with_concurrent_writes
        start_test_servlet(BidiFailOnce, tls: false) do |server|
          uri = "#{server.origin}/"
          q = Queue.new

          start_msg = "{\"message\":\"started\"}\n"
          pong_msg = "{\"message\":\"pong\"}\n"

          session = HTTPX.plugin(:stream_bidi)
                         .plugin(:retries, retry_change_requests: true, max_retries: 2)

          request = session.build_request(
            "POST",
            uri,
            headers: { "content-type" => "application/x-ndjson" },
            body: [start_msg],
            stream: true
          )

          response = session.request(request)

          # Writer thread - continues writing data regardless of retry
          writer_error = nil
          writer = Thread.start do
            4.times do
              msg = q.pop
              request << msg
            end
            request.close
          rescue StandardError => e
            writer_error = e
          end

          # Read responses and signal writer to send more
          chunks = []
          reader_error = nil
          begin
            response.each do |chunk|
              chunks << chunk
              q << pong_msg
            end
          rescue StandardError => e
            reader_error = e
          end

          writer.join(10)

          refute writer_error, "writer thread should not error: #{writer_error&.class}: #{writer_error&.message}"
          refute reader_error, "reader should not error: #{reader_error&.class}: #{reader_error&.message}"
          refute response.is_a?(HTTPX::ErrorResponse), "expected successful response"
          assert chunks.size >= 1, "expected to receive response chunks"
        end
      end

      def test_plugin_stream_bidi_read
        start_test_servlet(Bidi, tls: false) do |server|
          session = HTTPX.plugin(:stream_bidi).with(timeout: { request_timeout: 5 })
          request = build_bidi_request(session, server, "started")
          response = session.request(request)

          started_msg = bidi_reply("started")

          # requests and responses interleave in the same thread.
          assert response.read(started_msg.bytesize) == started_msg
          3.times do |i|
            request << bidi_msg("ping#{i}")
            reply = bidi_reply("ping#{i}")
            assert response.read(reply.bytesize) == reply
          end
          request.close
          assert response.read == "", "read() should return an empty string at EOF"
          verify_status(response, 200)
        end
      end

      def test_plugin_stream_bidi_write_before_read
        start_test_servlet(Bidi, tls: false) do |server|
          session = HTTPX.plugin(:stream_bidi).with(timeout: { request_timeout: 5 })
          request = build_bidi_request(session, server, "started")
          response = session.request(request)

          started = bidi_reply("started")
          # buffered before the request is sent.
          request << bidi_msg("early")
          assert response.read(started.bytesize) == started
          request << bidi_msg("late")
          request.close
          assert response.read == bidi_reply("early") + bidi_reply("late")
        end
      end

      def test_plugin_stream_bidi_read_with_writes_from_separate_thread
        start_test_servlet(Bidi, tls: false) do |server|
          session = HTTPX.plugin(:stream_bidi).with(timeout: { request_timeout: 10 })
          request = build_bidi_request(session, server, "started")
          response = session.request(request)
          messages = Array.new(50) { |i| "msg#{i}" }

          # writes as fast as possible, while the main thread reads.
          writer = Thread.start do
            messages.each { |m| request << bidi_msg(m) }
            request.close
          end

          payload = response.read
          writer.join

          assert payload == ["started", *messages].map { |m| bidi_reply(m) }.join,
                 "unexpected payload: #{payload.inspect}"
        end
      end

      def test_plugin_stream_bidi_read_fiber_concurrency
        start_test_servlet(Bidi, tls: false) do |server|
          session = HTTPX.plugin(:fiber_concurrency).plugin(:stream_bidi).with(timeout: { request_timeout: 5 })
          request = build_bidi_request(session, server, "started")
          events = []

          started = bidi_reply("started")
          ping = bidi_reply("ping")

          with_test_fiber_scheduler do
            response = session.request(request)

            Fiber.schedule do
              events << response.read(started.bytesize)
              # blocks this fiber only, until the writer fiber sends the next message.
              events << response.read(ping.bytesize)
              events << response.read
            end

            Fiber.schedule do
              sleep 0.5
              events << :writer
              request << bidi_msg("ping")
              request.close
            end
          end

          assert events == [started, :writer, ping, ""], "unexpected events: #{events.inspect}"
        end
      end if Fiber.respond_to?(:set_scheduler) && RUBY_VERSION >= "3.2.0"

      private

      def build_bidi_request(session, server, message)
        session.build_request(
          "POST",
          "#{server.origin}/",
          headers: { "content-type" => "application/x-ndjson" },
          body: [bidi_msg(message)],
          stream: true
        )
      end

      def bidi_msg(message)
        JSON.dump(message: message) << "\n"
      end

      def bidi_reply(message)
        JSON.dump(processed: { message: message }) << "\n"
      end
    end
  end
end
