# frozen_string_literal: true

module Requests
  module Plugins
    module Cookies
      using HTTPX::URIExtensions

      def test_plugin_cookies_get
        session = HTTPX.plugin(:cookies)
        response = session.get(cookies_uri)
        body = json_body(response)
        assert body.key?("cookies")
        assert body["cookies"].empty?

        session_response = session.with(cookies: [%w[abc def]]).get(cookies_uri)
        body = json_body(session_response)
        assert body.key?("cookies")
        assert body["cookies"]["abc"] == "def", "abc wasn't properly set"
      end

      def test_plugin_cookies_get_with_hash
        session = HTTPX.plugin(:cookies)
        session_response = session.with(cookies: [{ "name" => "abc", "value" => "def" }]).get(cookies_uri)
        body = json_body(session_response)
        assert body.key?("cookies")
        assert body["cookies"]["abc"] == "def", "abc wasn't properly set"
      end

      def test_plugin_cookies_get_with_cookie
        session = HTTPX.plugin(:cookies)
        session_response = session.with(cookies: [HTTPX::Plugins::Cookies::Cookie.new("abc", "def")]).get(cookies_uri)
        body = json_body(session_response)
        assert body.key?("cookies")
        assert body["cookies"]["abc"] == "def", "abc wasn't properly set"
      end

      def test_plugin_cookies_set
        session = HTTPX.plugin(:cookies)
        session_cookies = { "a" => "b", "c" => "d" }
        session_uri = cookies_set_uri(session_cookies)
        session_response = session.get(session_uri)
        verify_status(session_response, 302)
        verify_cookies(session.cookies[session_uri], session_cookies)

        # first request sets the session
        response = session.get(cookies_uri)
        body = json_body(response)
        assert body.key?("cookies")
        verify_cookies(body["cookies"], session_cookies)

        # second request reuses the session
        extra_cookie_response = session.with(cookies: { "e" => "f" }).get(cookies_uri)
        body = json_body(extra_cookie_response)
        assert body.key?("cookies")
        verify_cookies(body["cookies"], session_cookies.merge("e" => "f"))

        # redirect to a different origin only uses the option cookies
        other_origin_response = session.with(cookies: { "e" => "f" }).get(redirect_uri(origin("google.com")))
        verify_status(other_origin_response, 302)
        assert !other_origin_response.headers.key?("set-cookie"), "cookies should not transition to next origin"
      end

      def test_cookies_wrap
        session = HTTPX.plugin(:cookies).with(cookies: { "abc" => "def" })

        session.wrap do |_http|
          set_cookie_uri = cookies_set_uri("123" => "456")
          session_response = session.get(set_cookie_uri)
          verify_status(session_response, 302)

          session_response = session.get(cookies_uri)
          body = json_body(session_response)
          assert body.key?("cookies")
          assert body["cookies"]["abc"] == "def", "abc wasn't properly set"
          assert body["cookies"]["123"] == "456", "123 wasn't properly set"

          set_cookie_uri = cookies_set_uri("abc" => "123")
          session_response = session.get(set_cookie_uri)
          verify_status(session_response, 302)

          session_response = session.get(cookies_uri)
          body = json_body(session_response)
          assert body.key?("cookies")
          assert body["cookies"]["abc"] == "123", "abc wasn't properly set"
        end

        session_response = session.get(cookies_uri)
        body = json_body(session_response)
        assert body.key?("cookies")
        assert body["cookies"]["abc"] == "def", "abc wasn't properly set"
      end

      def test_plugin_cookies_follow_redirects
        session = HTTPX.plugin(:follow_redirects).plugin(:cookies)
        session_cookies = { "a" => "b", "c" => "d" }
        session_uri = cookies_set_uri(session_cookies)

        response = session.get(session_uri)
        verify_status(response, 200)
        assert response.uri.to_s == cookies_uri
        body = json_body(response)
        assert body.key?("cookies")
        verify_cookies(body["cookies"], session_cookies)
      end

      def test_plugin_cookies_follow_redirects_cookie_scope
        return if tls?

        start_test_servlet(CookieRedirectorServer) do |server|
          a = server.origin.to_s
          b = server.localhost_origin
          redirect = CookieRedirectorServer.method(:redirect_uri)
          cookie_at = ->(response) { json_body(response)["cookie"] }

          # caller cookies: same origin only
          session = HTTPX.plugin(:follow_redirects).plugin(:cookies).with(cookies: { "secret" => "1" })
          assert cookie_at[session.get(redirect[a, "#{a}/echo"])] == "secret=1"
          assert cookie_at[session.get(redirect[a, "#{b}/echo"])].nil?, "caller cookies should not be sent to other origins"
          assert cookie_at[session.get(redirect[a, redirect[b, "#{a}/echo"]])].nil?,
                 "caller cookies should not be sent after leaving the origin"

          # caller cookies via the "cookie" header option
          session = HTTPX.plugin(:follow_redirects).plugin(:cookies).with(headers: { "cookie" => "secret=1" })
          assert cookie_at[session.get(redirect[a, "#{a}/echo"])] == "secret=1"
          assert cookie_at[session.get(redirect[a, "#{b}/echo"])].nil?, "caller cookies should not be sent to other origins"

          # per-request "cookie" header: same origin only, and doesn't end up in the session jar
          session = HTTPX.plugin(:follow_redirects).plugin(:cookies)
          assert cookie_at[session.get(redirect[a, "#{a}/echo"], headers: { "cookie" => "secret=1" })] == "secret=1"
          assert cookie_at[session.get(redirect[a, "#{b}/echo"], headers: { "cookie" => "secret=1" })].nil?
          assert session.cookies.get("secret").nil?, "per-request cookies should not be stored in the session jar"

          # domain-scoped jar cookies are only sent to their domain
          session = HTTPX.plugin(:follow_redirects).plugin(:cookies)
          session.cookies.set(name: "secret", value: "1", domain: "127.0.0.1")
          assert cookie_at[session.get(redirect[a, "#{a}/echo"])] == "secret=1"
          assert cookie_at[session.get(redirect[a, "#{b}/echo"])].nil?, "cookie should only be sent to its domain"
          assert session.cookies.get_all("secret").size == 1, "session jar should not be polluted"

          # Set-Cookie without domain is host-only
          session = HTTPX.plugin(:follow_redirects).plugin(:cookies)
          assert cookie_at[session.get(redirect[a, "#{a}/echo", set: "froma=1; Path=/"])] == "froma=1"
          assert cookie_at[session.get(redirect[a, "#{b}/echo", set: "froma=2; Path=/"])].nil?,
                 "host-only cookie should not be sent to other hosts"
          assert cookie_at[session.get("#{b}/echo")].nil?, "host-only cookie should not be sent to other hosts"
          assert session.cookies.get("froma").domain == "127.0.0.1"

          # Set-Cookie for a domain the host doesn't domain-match is ignored
          session = HTTPX.plugin(:follow_redirects).plugin(:cookies)
          session.get(redirect[a, "#{a}/echo", set: "evil=1; Path=/; Domain=localhost"])
          assert session.cookies.get("evil").nil?
          assert cookie_at[session.get("#{b}/echo")].nil?
        end
      end

      def test_plugin_cookies_jar_management
        cookie_header = lambda do |response|
          JSON.parse(response.to_s)["headers"]
        end
        uri = build_uri("/headers")

        http = HTTPX.plugin(:cookies).with(cookies: { :a => 1, :b => 2 })
        verify_header(cookie_header.call(http.get(uri)), "Cookie", "a=1; b=2")

        http = http.with(cookies: { :a => 3 })
        verify_header(cookie_header.call(http.get(uri)), "Cookie", "a=3; b=2")

        verify_header(cookie_header.call(http.get(uri, cookies: { :a => 4 })), "Cookie", "a=4; b=2")

        http = http.with(headers: { "Cookie" => "a=1;f=6" })
        verify_header(cookie_header.call(http.get(uri)), "Cookie", "a=1; b=2; f=6")

        verify_header(cookie_header.call(http.get(uri, cookies: { :a => 4 })), "Cookie", "a=4; b=2; f=6")
      end

      private

      def cookies_uri
        build_uri("/cookies")
      end

      def cookies_set_uri(cookies)
        URI(build_uri("/cookies/set?#{URI.encode_www_form(cookies)}"))
      end

      def verify_cookies(jar, cookies)
        assert !jar.nil? && !jar.empty?, "there should be cookies in the response"
        assert jar.all? { |cookie|
          case cookie
          when HTTPX::Plugins::Cookies::Cookie
            cookies.one? { |k, v| k == cookie.name && v == cookie.value }
          else
            cookie_name, cookie_value = cookie
            cookies.one? { |k, v| k == cookie_name && v == cookie_value }
          end
        }, "jar should contain all expected cookies"
      end
    end
  end
end
