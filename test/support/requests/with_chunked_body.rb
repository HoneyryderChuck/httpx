# frozen_string_literal: true

module Requests
  module WithChunkedBody
    [
      [:sized, %w[this is chunked].each], # sized enumerator
      [:unsized, Enumerator.new { |y| %w[this is chunked].each { |chunk| y << chunk } }],
    ].each do |name, body|
      define_method :"test_#{name}_enumerator_body_is_chunked_and_terminated" do
        start_test_servlet(TestServer) do |server|
          server.mount_proc("/") do |req, res|
            res.body = "#{req["transfer-encoding"]}:#{req["content-length"]}:#{req.body}"
          end

          HTTPX.with(timeout: { request_timeout: 5 }).wrap do |session|
            uri = "#{server.origin}/"

            # the server only responds after reading the terminating CRLF of the chunked payload.
            response = session.post(uri, body: body)
            verify_status(response, 200)
            assert response.to_s == "chunked::thisischunked", "unexpected body (#{response})"

            # connection is still in a usable state
            verify_status(session.get(uri), 200)
          end
        end
      end
    end

    %w[post put patch delete].each do |meth|
      define_method :"test_#{meth}_chunked_body_params" do
        uri = build_uri("/#{meth}")
        response = HTTPX.with_headers("transfer-encoding" => "chunked")
                        .send(meth, uri, body: %w[this is a chunked response])
        verify_status(response, 200)
        body = json_body(response)
        verify_header(body["headers"], "Transfer-Encoding", "chunked")
        assert body.key?("data")
        # assert body["data"] == "thisisachunkedresponse",
        #   "unexpected body (#{body["data"]})"
      end

      define_method :"test_#{meth}_chunked_body_trailer" do
        uri = build_uri("/#{meth}")

        http = HTTPX.with_headers("transfer-encoding" => "chunked")

        total_time = start_time = nil
        trailered = false
        request = http.build_request(meth.upcase, uri, headers: { "trailer" => "X-Time-Spent" }, body: %w[this is a chunked response])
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
        verify_header(body["headers"], "Transfer-Encoding", "chunked")
        # httpbin sadly doesn't receive trailers...
        # verify_header(body["headers"], "X-Time-Spent", total_time.to_s)
        assert body.key?("data")
        assert trailered, "trailer callback wasn't called"
        # assert body["data"] == "thisisachunkedresponse",
        #   "unexpected body (#{body["data"]})"
      end
    end
  end
end
