# frozen_string_literal: true

module Requests
  module Plugins
    module OAuth
      def test_plugin_oauth_oauth_session
        with_oauth_metadata do |server|
          # from options
          oauth_session = HTTPX.plugin(:oauth).with_oauth_options(
            issuer: server.origin,
            client_id: "CLIENT_ID", client_secret: "SECRET",
            scope: "all"
          ).send(:oauth_session)

          assert oauth_session.token_endpoint == "#{server.origin}/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_basic"
          assert oauth_session.instance_variable_get(:@grant_type) == "client_credentials"
          assert oauth_session.instance_variable_get(:@scope) == %w[all]
          assert oauth_session.instance_variable_get(:@audience).nil?

          # with audience
          oauth_session = HTTPX.plugin(:oauth).with_oauth_options(
            issuer: server.origin,
            client_id: "CLIENT_ID", client_secret: "SECRET",
            scope: "all",
            audience: "audience"
          ).send(:oauth_session)

          assert oauth_session.token_endpoint.to_s == "#{server.origin}/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_basic"
          assert oauth_session.instance_variable_get(:@grant_type) == "client_credentials"
          assert oauth_session.instance_variable_get(:@scope) == %w[all]
          assert oauth_session.instance_variable_get(:@audience) == "audience"

          # from options, pointing to refresh
          oauth_session = HTTPX.plugin(:oauth).with_oauth_options(
            issuer: "https://smthelse",
            token_endpoint_auth_method: "client_secret_post",
            client_id: "CLIENT_ID", client_secret: "SECRET",
            refresh_token: "REFRESH_TOKEN", access_token: "TOKEN",
            scope: %w[foo bar]
          ).send(:oauth_session)
          assert oauth_session.token_endpoint.to_s == "https://smthelse/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_post"
          assert oauth_session.instance_variable_get(:@grant_type) == "refresh_token"
          assert oauth_session.instance_variable_get(:@scope) == %w[foo bar]

          # from oauth server metadata url
          session = HTTPX.plugin(:oauth).with_oauth_options(
            issuer: server.origin,
            client_id: "CLIENT_ID", client_secret: "SECRET",
          )
          oauth_session = session.send(:oauth_session)
          oauth_session.send(:load, session)

          assert oauth_session.token_endpoint.to_s == "#{server.origin}/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_basic"
          assert oauth_session.instance_variable_get(:@grant_type) == "client_credentials"
          assert oauth_session.instance_variable_get(:@scope) == %w[openid profile email address phone offline_access]

          # from hash
          HTTPX.plugin(:oauth).with_oauth_options(
            issuer: server.origin,
            client_id: "CLIENT_ID", client_secret: "SECRET",
            scope: "all"
          ).send(:oauth_session)
          assert oauth_session.token_endpoint.to_s == "#{server.origin}/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_basic"
          assert oauth_session.instance_variable_get(:@grant_type) == "client_credentials"
          assert oauth_session.instance_variable_get(:@scope) == %w[openid profile email address phone offline_access]

          assert_raises(HTTPX::Error) do
            HTTPX.plugin(:oauth).with_oauth_options(
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET",
              token_endpoint_auth_method: "unsupported"
            )
          end

          assert_raises(HTTPX::Error) do
            HTTPX.plugin(:oauth).with_oauth_options(
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET",
              grant_type: "implicit_grant" # not supported
            )
          end

          assert_raises(ArgumentError) do
            HTTPX.plugin(:oauth).with_oauth_options("wrong")
          end
        end
      end

      def test_plugin_oauth_access_token_audience
        with_oauth_metadata do |server|
          http = HTTPX.plugin(
            :oauth,
            oauth_options: {
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET",
              scope: "all"
            }
          )
          http_aud = http.with_oauth_options(
            issuer: server.origin,
            client_id: "CLIENT_ID", client_secret: "SECRET",
            scope: "all", audience: "audience"
          )

          access_token = http.send(:oauth_session).fetch_access_token(http)
          aud_access_token = http_aud.send(:oauth_session).fetch_access_token(http_aud)

          assert access_token == "CLIENT-CREDS-AUTH"
          assert aud_access_token == "CLIENT-CREDS-AUTH-audience"
        end
      end

      def test_plugin_oauth_client_credentials
        with_oauth_metadata do |server|
          session = HTTPX.plugin(
            :oauth, oauth_options: {
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET", scope: "all"
            }
          )

          client_creds_uri = build_uri("/client-credentials-authed", server.origin)

          response = HTTPX.get(client_creds_uri)
          verify_status(response, 401)

          response = session.get(client_creds_uri)
          verify_status(response, 200)
        end
      end

      def test_plugin_oauth_refresh_oauth_tokens
        with_oauth_metadata do |server|
          session = HTTPX.plugin(
            :oauth, oauth_options: {
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET", scope: "all"
            }
          )
          oauth_session = session.send(:oauth_session)
          assert oauth_session.access_token.nil?
          session.refresh_oauth_tokens!
          assert !oauth_session.access_token.nil?
        end
      end

      def test_plugin_oauth_expires_in
        with_oauth_metadata(expires_in: 1) do |server|
          session = HTTPX.plugin(
            :oauth,
            oauth_options: {
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET", scope: "all"
            }
          )
          oauth_session = session.send(:oauth_session)
          token = oauth_session.fetch_access_token(session)
          assert token == oauth_session.access_token
          sleep(2)
          assert oauth_session.access_token.nil?
        end
      end

      def test_plugin_oauth_retries_refresh_token_on_retry
        with_oauth_metadata do |server|
          session = HTTPX.plugin(:retries).plugin(
            :oauth,
            oauth_options: {
              issuer: server.origin,
              token_endpoint_auth_method: "client_secret_post",
              client_id: "CLIENT_ID", client_secret: "SECRET",
              refresh_token: "REFRESH_TOKEN", access_token: "TOKEN", scope: %w[foo bar]
            }
          )

          refresh_token_uri = build_uri("/refresh-token-authed", server.origin)

          response = HTTPX.get(refresh_token_uri)
          verify_status(response, 401)

          response = session.get(refresh_token_uri)
          verify_status(response, 200)
        end
      end

      def test_plugin_oauth_token_endpoint_refusal
        with_oauth_metadata do |server|
          session = HTTPX.plugin(:retries).plugin(
            :oauth,
            oauth_options: {
              issuer: server.origin, token_endpoint: "#{server.origin}/token",
              token_endpoint_auth_method: "client_secret_post",
              client_id: "CLIENT_ID", client_secret: "WRONG"
            }
          )

          response = session.get(build_uri("/client-credentials-authed", server.origin))

          # the token request is not retried on 401, and its failure fails the request.
          verify_error_response(response, HTTPX::Plugins::Auth::AuthHeaderValueError)
          assert response.error.cause.is_a?(HTTPX::HTTPError)
          assert response.error.cause.status == 401
          assert server.token_requests.size == 1, "expected 1 token request (was #{server.token_requests.size})"
        end
      end

      [
        ["application/json", JSON.dump({ "token_type" => "bearer" })],
        ["application/json", JSON.dump({ "access_token" => "" })],
        ["application/json", JSON.dump(%w[CLIENT-CREDS-AUTH])],
        ["application/json", "{nope"],
        ["text/html", "<html></html>"],
      ].each_with_index do |token_response, idx|
        define_method :"test_plugin_oauth_token_response_without_access_token_#{idx}" do
          with_oauth_metadata(token_response: token_response) do |server|
            session = HTTPX.plugin(
              :oauth,
              oauth_options: {
                issuer: server.origin, token_endpoint: "#{server.origin}/token",
                client_id: "CLIENT_ID", client_secret: "SECRET"
              }
            )

            # the request is not sent without authorization.
            response = session.get(build_uri("/client-credentials-authed", server.origin))
            verify_error_response(response, HTTPX::Plugins::Auth::AuthHeaderValueError)
            assert response.error.cause.is_a?(HTTPX::Plugins::OAuth::TokenResponseError)
            assert server.token_requests.size == 1
          end
        end
      end

      def test_plugin_oauth_token_endpoint_skips_discovery
        with_oauth_metadata do |server|
          session = HTTPX.plugin(
            :oauth,
            oauth_options: {
              issuer: server.origin, token_endpoint: "#{server.origin}/token",
              token_endpoint_auth_method: "client_secret_post",
              client_id: "CLIENT_ID", client_secret: "SECRET"
            }
          )

          response = session.get(build_uri("/client-credentials-authed", server.origin))
          verify_status(response, 200)

          assert server.metadata_requests.zero?
          token_request = server.token_requests.first
          assert token_request["grant_type"] == "client_credentials"
          assert !token_request.key?("scope"), "expected no scope (was #{token_request["scope"].inspect})"
        end
      end

      def test_plugin_oauth_refresh_token_grant_type
        with_oauth_metadata do |server|
          session = HTTPX.plugin(
            :oauth,
            oauth_options: {
              issuer: server.origin,
              token_endpoint_auth_method: "client_secret_post",
              client_id: "CLIENT_ID", client_secret: "SECRET",
              grant_type: "client_credentials", refresh_token: "REFRESH_TOKEN", scope: "all"
            }
          )

          # the refresh token is preferred, so its grant type is the one sent.
          response = session.get(build_uri("/refresh-token-authed", server.origin))
          verify_status(response, 200)
          assert server.token_requests.first["grant_type"] == "refresh_token"
        end
      end

      def test_plugin_oauth_token_expiry_leeway
        with_oauth_metadata(expires_in: 3600) do |server|
          oauth_options = { issuer: server.origin, client_id: "CLIENT_ID", client_secret: "SECRET", scope: "all" }

          session = HTTPX.plugin(:oauth, oauth_options: oauth_options.merge(token_expiry_leeway: 60))
          oauth_session = session.send(:oauth_session)
          oauth_session.fetch_access_token(session)
          assert_in_delta Time.now.to_i + 3600 - 60, oauth_session.expires_at, 1

          # a leeway as long as the token lifetime retires it at once.
          session = HTTPX.plugin(:oauth, oauth_options: oauth_options.merge(token_expiry_leeway: 3600))
          oauth_session = session.send(:oauth_session)
          oauth_session.fetch_access_token(session)
          sleep(1)
          assert oauth_session.access_token.nil?

          assert_raises(TypeError) do
            HTTPX.plugin(:oauth, oauth_options: oauth_options.merge(token_expiry_leeway: -1))
          end
        end
      end

      def test_plugin_oauth_branch_shares_oauth_session
        with_oauth_metadata do |server|
          oauth_options = { issuer: server.origin, client_id: "CLIENT_ID", client_secret: "SECRET", scope: "all" }
          session = HTTPX.plugin(:oauth, oauth_options: oauth_options)
          uri = build_uri("/client-credentials-authed", server.origin)

          verify_status(session.get(uri), 200)

          branched = session.with(timeout: { request_timeout: 5 })
          assert branched.send(:oauth_session).equal?(session.send(:oauth_session))
          verify_status(branched.get(uri), 200)
          assert server.token_requests.size == 1, "expected 1 token request (was #{server.token_requests.size})"

          other = session.with(oauth_options: oauth_options.merge(audience: "audience"))
          assert !other.send(:oauth_session).equal?(session.send(:oauth_session))
        end
      end

      def test_plugin_oauth_skip_auth_header_is_local_to_the_caller
        with_oauth_metadata do |server|
          session = HTTPX.plugin(
            :oauth,
            oauth_options: { issuer: server.origin, client_id: "CLIENT_ID", client_secret: "SECRET", scope: "all" }
          )
          uri = build_uri("/client-credentials-authed", server.origin)

          skipping = Thread::Queue.new
          done = Thread::Queue.new
          skipper = Thread.new do
            session.skip_auth_header do
              skipping << true
              done.pop
              session.get(uri)
            end
          end
          skipping.pop

          # another thread is inside skip_auth_header, which does not apply to this one.
          response = session.get(uri)
          done << true

          verify_status(response, 200)
          verify_status(skipper.value, 401)
        end
      end

      def test_plugin_oauth_retries_sent_change_request_on_401
        with_oauth_metadata do |server|
          session = HTTPX.plugin(RequestInspector).plugin(:retries).plugin(
            :oauth,
            oauth_options: {
              issuer: server.origin, token_endpoint: "#{server.origin}/token",
              client_id: "CLIENT_ID", client_secret: "SECRET", access_token: "EXPIRED"
            }
          )

          # a 401 says the request was rejected, so it's sent again (with a new token) although
          # it was fully buffered and is not idempotent.
          response = session.post(build_uri("/client-credentials-authed", server.origin), json: { a: 1 })

          verify_status(response, 200)
          # (the new token is requested in between, through the same session)
          statuses = session.total_responses.select { |r| r.uri.path == "/client-credentials-authed" }.map(&:status)
          assert statuses == [401, 200], "expected a 401 and its retry (was #{statuses})"
        end
      end

      def test_plugin_oauth_deprecated_oauth_session_option
        with_oauth_metadata do |server|
          oauth_session = nil
          assert_output(nil, /DEPRECATION WARNING: option `:oauth_session` is deprecated/) do
            # from options
            oauth_session = HTTPX.plugin(:oauth).with_oauth_session(
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET",
              scope: "all"
            ).send(:oauth_session)
          end

          assert oauth_session.token_endpoint == "#{server.origin}/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_basic"
          assert oauth_session.instance_variable_get(:@grant_type) == "client_credentials"
          assert oauth_session.instance_variable_get(:@scope) == %w[all]
          assert oauth_session.instance_variable_get(:@audience).nil?
        end
      end

      def test_plugin_oauth_deprecated_oauth_auth
        with_oauth_metadata do |server|
          oauth_session = nil
          assert_output(nil, /DEPRECATION WARNING: `oauth_auth` is deprecated/) do
            # from options
            oauth_session = HTTPX.plugin(:oauth).oauth_auth(
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET",
              scope: "all"
            ).send(:oauth_session)
          end

          assert oauth_session.token_endpoint == "#{server.origin}/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_basic"
          assert oauth_session.instance_variable_get(:@grant_type) == "client_credentials"
          assert oauth_session.instance_variable_get(:@scope) == %w[all]
          assert oauth_session.instance_variable_get(:@audience).nil?
        end
      end

      def test_plugin_oauth_deprecated_with_access_token
        with_oauth_metadata do |server|
          oauth_session = nil
          assert_output(nil, /DEPRECATION WARNING: `with_access_token` is deprecated/) do
            # from oauth server metadata url
            session = HTTPX.plugin(:oauth).with_oauth_options(
              issuer: server.origin,
              client_id: "CLIENT_ID", client_secret: "SECRET",
            )
            oauth_session = session.with_access_token.send(:oauth_session)
          end

          assert oauth_session.token_endpoint == "#{server.origin}/token"
          assert oauth_session.token_endpoint_auth_method == "client_secret_basic"
          assert oauth_session.instance_variable_get(:@grant_type) == "client_credentials"
          assert oauth_session.instance_variable_get(:@scope) == %w[openid profile email address phone offline_access]
          assert oauth_session.access_token == "CLIENT-CREDS-AUTH"
        end
      end

      private

      def with_oauth_metadata(metadata = {}, **kwargs)
        start_test_servlet(OAuthProviderServer, **kwargs) do |server|
          server.metadata.merge!(metadata)
          yield server
        end
      end
    end
  end
end
