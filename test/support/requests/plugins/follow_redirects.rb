# frozen_string_literal: true

module Requests
  module Plugins
    module FollowRedirects
      def test_plugin_follow_redirects
        no_redirect_response = HTTPX.get(redirect_uri)
        verify_status(no_redirect_response, 302)
        verify_header(no_redirect_response.headers, "location", redirect_location)

        session = HTTPX.plugin(:follow_redirects)
        redirect_response = session.get(redirect_uri)
        verify_status(redirect_response, 200)
        body = json_body(redirect_response)
        assert body.key?("url"), "url should be set"
        assert body["url"] == redirect_location, "url should have been the given redirection url"
      end

      def test_plugin_follow_redirects_on_post_302
        session = HTTPX.plugin(:follow_redirects)
        redirect_response = session.post(redirect_uri, body: "bang")
        verify_status(redirect_response, 200)
        body = json_body(redirect_response)
        assert body.key?("url"), "url should be set"
        assert body["url"] == redirect_location, "url should have been the given redirection url"

        request = redirect_response.instance_variable_get(:@request)
        assert request.uri.to_s == redirect_location
        assert request.verb == "GET"
        verify_no_header(request.headers, "content-type")
        verify_no_header(request.headers, "content-length")

        root_request = request.root_request
        assert root_request.uri.to_s == redirect_uri
        assert root_request.verb == "POST"
        verify_header(root_request.headers, "content-type", "application/octet-stream")
        verify_header(root_request.headers, "content-length", "4")
      end

      def test_plugin_follow_redirects_on_post_307
        return if tls?

        start_test_servlet(Redirector307Server) do |server|
          uri = "#{server.origin}/307"
          session = HTTPX.plugin(:follow_redirects)
          redirect_response = session.post(uri, body: "bang")
          verify_status(redirect_response, 200)
          assert redirect_response.body == "ok"

          request = redirect_response.instance_variable_get(:@request)
          assert request.uri.to_s == "#{server.origin}/"
          assert request.verb == "POST"
          verify_header(request.headers, "content-type", "application/octet-stream")
          verify_header(request.headers, "content-length", "4")

          root_request = request.root_request
          assert root_request.uri.to_s == "#{server.origin}/307"
          assert root_request.verb == "POST"
          verify_header(root_request.headers, "content-type", "application/octet-stream")
          verify_header(root_request.headers, "content-length", "4")
        end
      end

      def test_plugin_follow_redirects_credentials_only_to_same_origin
        return if tls?

        start_test_servlet(CookieRedirectorServer) do |server|
          a = server.origin.to_s
          b = server.localhost_origin
          headers = { "cookie" => "secret=1", "authorization" => "Bearer token" }
          session = HTTPX.plugin(:follow_redirects)
          redirect = CookieRedirectorServer.method(:redirect_uri)

          # same origin
          echo = json_body(session.get(redirect[a, "#{a}/echo"], headers: headers))
          assert echo["cookie"] == "secret=1"
          assert echo["authorization"] == "Bearer token"

          # other origin
          echo = json_body(session.get(redirect[a, "#{b}/echo"], headers: headers))
          assert echo["cookie"].nil?, "cookie header should not be sent to other origins"
          assert echo["authorization"].nil?, "authorization header should not be sent to other origins"

          # other origin, then another hop in that origin
          echo = json_body(session.get(redirect[a, redirect[b, "#{b}/echo"]], headers: headers))
          assert echo["cookie"].nil?, "cookie header should not be sent to other origins"
          assert echo["authorization"].nil?, "authorization header should not be sent to other origins"

          # other origin, then back to the original origin
          echo = json_body(session.get(redirect[a, redirect[b, "#{a}/echo"]], headers: headers))
          assert echo["cookie"].nil?, "cookie header should not be sent after leaving the origin"
          assert echo["authorization"].nil?, "authorization header should not be sent after leaving the origin"

          # opt-in
          echo = json_body(session.with(allow_auth_to_other_origins: true).get(redirect[a, "#{b}/echo"], headers: headers))
          assert echo["cookie"] == "secret=1"
          assert echo["authorization"] == "Bearer token"
        end
      end

      def test_plugin_follow_redirects_no_location_no_follow
        session = HTTPX.plugin(:follow_redirects)

        response = session.with(headers: { "if-none-match" => "justforcingcachedresponse" }).get(redirect_no_follow_uri)
        verify_status(response, 304)
      end

      def test_plugin_follow_redirects_relative_path
        start_test_servlet(TestServer) do |server|
          server.mount_proc("/redirect/here") do |_req, res|
            res.status = 302
            res["location"] = "../get"
          end
          server.mount_proc("/get") { |req, res| res.body = req.path }

          session = HTTPX.plugin(:follow_redirects)
          redirect_response = session.get("#{server.origin}/redirect/here")
          verify_status(redirect_response, 200)
          assert redirect_response.to_s == "/get", "should have been redirected to /get"
        end
      end

      def test_plugin_follow_redirects_default_max_redirects
        session = HTTPX.plugin(:follow_redirects)

        response = session.get(max_redirect_uri(3))
        verify_status(response, 200)

        response = session.get(max_redirect_uri(4))
        verify_status(response, 302)
      end

      def test_plugin_follow_redirects_max_redirects
        session = HTTPX.plugin(:follow_redirects)

        response = session.max_redirects(1).get(max_redirect_uri(1))
        verify_status(response, 200)

        response = session.max_redirects(1).get(max_redirect_uri(2))
        verify_status(response, 302)
      end

      def test_plugin_follow_redirects_retry_after
        session = HTTPX.plugin(SessionWithMockResponse, mock_status: 302, mock_headers: { "retry-after" => "2" }).plugin(:follow_redirects)

        before_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)
        response = session.get(max_redirect_uri(1))
        after_time = Process.clock_gettime(Process::CLOCK_MONOTONIC, :second)

        verify_status(response, 200)

        total_time = after_time - before_time
        assert total_time >= 2, "request didn't take as expected to redirect (#{total_time} secs)"
      end

      def test_plugin_follow_redirects_retry_after_with_request_timeout
        session = HTTPX.plugin(SessionWithMockResponse, mock_status: 302, mock_headers: { "retry-after" => "2" }).plugin(:follow_redirects)

        timeout_response = session.get(max_redirect_uri(2), timeout: { request_timeout: 1 })
        verify_error_response(timeout_response, HTTPX::RequestTimeoutError)
      end

      def test_plugin_follow_redirects_total_request_timeout_across_redirects
        uri = max_redirect_uri(20) # high enough that the timeout should apply
        session = HTTPX.plugin(RequestInspector)
                       .plugin(SessionWithMockResponse, mock_tries: 4, mock_status: 302, mock_headers: { "retry-after" => "2" })
                       .plugin(:follow_redirects)
                       .max_redirects(200)
                       .with(timeout: { total_request_timeout: 8 })
        response = session.get(uri)
        verify_error_response(response, HTTPX::TotalRequestTimeoutError)
        assert session.total_responses.size > 2, "not enough redirections happening"
      end

      def test_plugin_follow_insecure_no_insecure_downgrade
        return unless tls?

        session = HTTPX.plugin(:follow_redirects).max_redirects(1)
        response = session.get(insecure_redirect_uri)
        verify_error_response(response)

        insecure_session = HTTPX.plugin(:follow_redirects)
                                .max_redirects(1)
                                .with(follow_insecure_redirects: true)
        insecure_response = insecure_session.get(insecure_redirect_uri)
        verify_status(insecure_response, 200)

        assert insecure_response.is_a?(HTTPX::Response),
               "request should follow insecure URLs (instead: #{insecure_response.status})"
      end

      def test_plugin_follow_redirects_removes_authorization_header
        return if tls?

        session = HTTPX.plugin(:follow_redirects).with(headers: { "authorization" => "Bearer SECRET" })

        # response = session.get(max_redirect_uri(1))
        # verify_status(response, 200)
        # body = json_body(response)
        # assert body["headers"].key?("Authorization")

        response = session.get(redirect_uri("#{httpbin_no_proxy}/get"))
        verify_status(response, 200)
        body = json_body(response)
        assert !body["headers"].key?("Authorization")

        response = session.with(allow_auth_to_other_origins: true).get(redirect_uri("#{httpbin_no_proxy}/get"))
        verify_status(response, 200)
        body = json_body(response)
        assert body["headers"].key?("Authorization")
      end

      def test_plugin_follow_redirects_auth_plugin_credentials_only_to_same_origin
        return if tls?

        start_test_servlet(CookieRedirectorServer) do |server|
          a = server.origin.to_s
          b = server.localhost_origin
          redirect = CookieRedirectorServer.method(:redirect_uri)

          session = HTTPX.plugin(:follow_redirects).plugin(:auth).bearer_auth("SECRET")

          # same origin cookie
          echo = json_body(session.get(redirect[a, "#{a}/echo"]))
          assert echo["authorization"] == "Bearer SECRET"

          # different origin cookie
          echo = json_body(session.get(redirect[a, "#{b}/echo"]))
          assert echo["authorization"].nil?

          # different origin cookie and back to same origin, headers should be gone after leaving
          echo = json_body(session.get(redirect[a, redirect[b, "#{a}/echo"]]))
          assert echo["authorization"].nil?

          # different origin cookie, allowed to go
          echo = json_body(session.with(allow_auth_to_other_origins: true).get(redirect[a, "#{b}/echo"]))
          assert echo["authorization"] == "Bearer SECRET"

          basic_session = HTTPX.plugin(:follow_redirects).plugin(:basic_auth).basic_auth("user", "pass")

          # different origin authorization header
          echo = json_body(basic_session.get(redirect[a, "#{b}/echo"]))
          assert echo["authorization"].nil?

          hop = 0
          dyn_session = HTTPX.plugin(:follow_redirects).plugin(:auth).authorization { (hop += 1) == 1 ? nil : "Bearer HOP#{hop}" }
          # same origin authorization header
          echo = json_body(dyn_session.get(redirect[a, redirect[a, "#{a}/echo"]]))
          assert echo["authorization"] == "Bearer HOP2"
        end
      end

      def test_plugin_follow_redirects_redirect_on
        session = HTTPX.plugin(:follow_redirects).with(redirect_on: ->(location_uri) { !location_uri.path.end_with?("1") })
        redirect_response = session.get(max_redirect_uri(3))

        verify_status(redirect_response, 302)
        verify_header(redirect_response.headers, "location", "/relative-redirect/1")
      end

      private

      def redirect_uri(redirect_uri = redirect_location)
        build_uri("/redirect-to?url=#{redirect_uri}")
      end

      def redirect_no_follow_uri
        build_uri("/cache") # 304
      end

      def max_redirect_uri(n)
        build_uri("/redirect/#{n}")
      end

      def insecure_redirect_uri
        build_uri("/redirect-to?url=http://www.google.com")
      end

      def redirect_location
        build_uri("/get")
      end
    end
  end
end
