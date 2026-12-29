# frozen_string_literal: true

module Requests
  module Pipelining
    def test_http1_pipelining_unsupported_resends_unanswered_requests
      with_interrupted_pipeline(3) do |http, server|
        starts = track_request_starts(http)
        assert http.get("/a", "/b", "/c").map(&:to_s) == %w[OK OK OK]
        assert http.get("/d", "/e").map(&:to_s) == %w[OK OK]

        assert server.paths == %w[/a /b /c /b /c /d /e]
        assert starts == [0, 0, 0, 1, 2, 3, 4], "retries and later batches should stay sequential: #{starts}"
      end
    end

    def test_http1_pipeline_resends_partial_and_unanswered_requests
      partial = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\npartial"
      with_interrupted_pipeline(3, PipeliningUnsupportedServer::RESPONSE + partial) do |http, server|
        starts = track_request_starts(http)
        requests = %w[/a /b /c].map { |path| http.build_request("GET", path) }
        resets = []
        requests.each { |req| req.on(:idle) { resets << req.path } }

        assert http.request(*requests).map(&:to_s) == %w[OK OK OK]
        assert server.paths == %w[/a /b /c /b /c]
        assert resets == %w[/b /c], "expected one reset per unfinished request: #{resets}"
        assert starts == [0, 0, 0, 1, 2]
      end
    end

    def test_http1_pipeline_retries_earlier_request_when_later_write_times_out
      partial = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\npartial"
      with_interrupted_pipeline(2, partial) do |http, server|
        http = http.with(timeout: { write_timeout: 0.2 })
        get = http.build_request("GET", "/a")
        put = http.build_request("PUT", "/b", headers: { "expect" => "100-continue" }, body: "payload")

        first, second = http.request(get, put)

        verify_error_response(second, HTTPX::WriteTimeoutError)
        assert server.paths == %w[/a /b /a], "expected only the GET to be resent: #{server.paths}"
        assert first.to_s == "OK"
      end
    end

    def test_http1_pipeline_reconnects_after_close_delimited_response
      with_interrupted_pipeline(2, "HTTP/1.1 200 OK\r\n\r\ncomplete") do |http, server|
        responses = http.request([["GET", "/a"], ["GET", "/b"], ["POST", "/c"]])

        assert responses.map(&:to_s) == %w[complete OK OK]
        assert server.paths == %w[/a /b /b /c]
      end
    end

    def test_http1_pipeline_falls_back_after_http_1_0_response
      with_interrupted_pipeline(3, "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nOK") do |http, server|
        starts = track_request_starts(http)
        assert http.get("/a", "/b", "/c").map(&:to_s) == %w[OK OK OK]
        assert server.paths == %w[/a /b /c /b /c]
        assert starts == [0, 0, 0, 1, 2]
      end
    end

    def test_http1_pipeline_does_not_replay_a_disconnected_post
      # The second request can be in either the parser or the pending queue.
      [2, 1].each do |limit|
        with_interrupted_pipeline(1, "") do |http, server|
          first, second = http.with(max_requests: limit).post("/a", "/b", body: "payload")

          verify_error_response(first, EOFError)
          verify_status(second, 200)
          assert server.paths == %w[/a /b]
        end
      end
    end

    def test_http1_pipeline_fails_all_requests_waiting_for_a_failed_tunnel
      start_test_servlet(PipeliningUnsupportedServer, 1, "") do |server|
        http = HTTPX.plugin(:proxy).with_proxy(uri: server.origin)
        responses = http.get("https://example.com/a", "https://example.com/b")

        responses.each { |response| verify_error_response(response, EOFError) }
        assert server.paths == %w[example.com:443]
      end
    end

    def test_http1_pipelines_only_consecutive_idempotent_requests
      start_test_servlet(TestServer) do |server|
        server.mount_proc("/") { |req, res| res.body = req.path }
        http = HTTPX.plugin(:callbacks).with(origin: server.origin)
        starts = track_request_starts(http)

        methods = %w[GET GET POST POST GET POST GET GET GET]
        requests = methods.each_with_index.map do |verb, i|
          [verb, "/#{i}", verb == "POST" ? { body: "payload" } : {}]
        end
        responses = http.request(requests)

        assert responses.map(&:to_s) == %w[/0 /1 /2 /3 /4 /5 /6 /7 /8]
        assert starts == [0, 0, 2, 3, 4, 5, 6, 6, 6], "completed responses at each request start: #{starts}"
      end
    end

    private

    def with_interrupted_pipeline(*args)
      start_test_servlet(PipeliningUnsupportedServer, *args) do |server|
        HTTPX.plugin(:callbacks).with(origin: server.origin, timeout: { total_request_timeout: 5 }).wrap do |http|
          yield http, server
        end
      end
    end

    # Requests starting before the previous response completes share a pipeline.
    def track_request_starts(http)
      completed = 0
      starts = []
      http.on_request_started { starts << completed }
      http.on_response_completed { completed += 1 }
      starts
    end
  end
end
