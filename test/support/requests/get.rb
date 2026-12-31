# frozen_string_literal: true

require "time"

module Requests
  using HTTPX::URIExtensions

  module Get
    def test_http_get
      uri = build_uri("/get")
      response = HTTPX.get(uri)
      verify_status(response, 200)
      verify_body_length(response)

      return unless can_run_ractor_tests?

      response2 = Ractor.new(uri) do |uri|
        HTTPX.with(resolver_options: { cache: false }).get(uri)
      end.value

      verify_status(response2, 200)
      verify_body_length(response2)
    end

    def test_http_get_option_origin
      uri = URI(build_uri("/get"))
      response = HTTPX.with(origin: uri.origin).get(uri.path)
      verify_status(response, 200)
      verify_body_length(response)
    end

    def test_http_get_option_origin_base_path
      status_uri = URI(build_uri("/status"))
      http = HTTPX.with(origin: status_uri.origin, base_path: status_uri.request_uri)
      response = http.get("/200")
      verify_status(response, 200)
      assert response.uri.request_uri == "#{status_uri.request_uri}/200"
    end

    def test_http_get_request
      uri = build_uri("/get")
      response = HTTPX.request("GET", uri)
      verify_status(response, 200)
      verify_body_length(response)
    end

    def test_http_get_build_request
      uri = build_uri("/get")
      HTTPX.wrap do |http|
        request = http.build_request("GET", uri)
        response = http.request(request)
        verify_status(response, 200)
        verify_body_length(response)
      end
    end

    def test_get_multiple_same_options
      uri = build_uri("/get")

      session = HTTPX.plugin(SessionWithPool)

      response1, response2 = session.get(uri, uri, headers: { "x-foo" => "bar" })

      verify_status(response1, 200)
      verify_body_length(response1)
      body1 = json_body(response1)
      verify_header(body1["headers"], "X-Foo", "bar")

      verify_status(response2, 200)
      verify_body_length(response2)
      body2 = json_body(response2)
      verify_header(body2["headers"], "X-Foo", "bar")
    end

    def test_get_multiple_same_origin
      uri = build_uri("/delay/2")

      session = HTTPX.plugin(SessionWithPool)

      response1, response2 = session.get(uri, uri)

      verify_status(response1, 200)
      verify_body_length(response1)

      verify_status(response2, 200)
      verify_body_length(response2)

      assert session.resolvers.size == 1
    end

    def test_get_multiple_different_origin
      session = HTTPX.plugin(SessionWithPool)

      req1 = ["/delay/2", { origin: origin(httpbin) }]
      req2 = ["/delay/2", { origin: httpbin_no_proxy }]

      response1, response2 = session.get(req1, req2)

      verify_status(response1, 200)
      verify_body_length(response1)

      verify_status(response2, 200)
      verify_body_length(response2)

      num_resolvers = session.resolvers.size
      assert num_resolvers == 1, "should have only had 1 resolver, was #{num_resolvers}"
    end

    def test_get_multiple_no_concurrency
      uri = build_uri("/delay/2")
      response1, response2 = HTTPX.plugin(:persistent).get(uri, uri, max_concurrent_requests: 1)

      verify_status(response1, 200)
      verify_body_length(response1)

      verify_status(response2, 200)
      verify_body_length(response2)

      assert response1.to_s == response2.to_s, "request should have been the same"

      date1 = Time.parse(response1.headers["date"])
      date2 = Time.parse(response2.headers["date"])

      # I test for greater than 2 due to the concurrent test, which affect the times.
      # However, most important is, it takes certainly more than 2 seconds.
      time_it_took = (date2 - date1).abs
      assert time_it_took >= 2, "time between requests took < 2 secs (actual: #{time_it_took} secs)"
    end

    def test_get_http_accept
      uri = build_uri("/get")
      response = HTTPX.accept("text/html").get(uri)
      verify_status(response, 200)
      request = response.instance_variable_get(:@request)
      verify_header(request.headers, "accept", "text/html")
      response.close
    end

    def test_get_idn
      response = HTTPX.get("http://bücher.ch")
      verify_status(response, 301)
      verify_header(response.headers, "location", "https://www.buecher.de")

      response.close

      assert response.instance_variable_get(:@request).authority == "xn--bcher-kva.ch"
    end

    def test_get_non_ascii
      response = HTTPX.get(build_uri("/get?q=ã"))
      verify_status(response, 200)
      response.close
    end

    def test_query
      uri = build_uri("/anything")

      # TODO: remove alpn_protocols when nghttpx supports proxying QUERY requests.
      response = HTTPX.with(ssl: { alpn_protocols: %w[http/1.1] }).query(uri, json: { "q" => "this is a test" })
      verify_status(response, 200)
      body = json_body(response)
      assert body["method"] == "QUERY"
      verify_uploaded(body, "json", "q" => "this is a test")

      request = response.instance_variable_get(:@request)
      assert request.verb == "QUERY"
      assert request.idempotent?
    end
  end
end
