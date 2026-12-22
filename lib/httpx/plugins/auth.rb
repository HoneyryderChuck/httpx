# frozen_string_literal: true

module HTTPX
  module Plugins
    #
    # This plugin adds a shim +authorization+ method to the session, which will fill
    # the HTTP Authorization header, and another, +bearer_auth+, which fill the "Bearer " prefix
    # in its value.
    #
    # https://gitlab.com/os85/httpx/wikis/Auth#auth
    #
    module Auth
      def self.subplugins
        {
          retries: AuthRetries,
          follow_redirects: FollowRedirectsAuth,
        }
      end

      # error raised when the auth header value could not be generated.
      class AuthHeaderValueError < Error
      end

      # adds support for the following options:
      #
      # :auth_header_value :: the token to use as a string, or a callable which returns a string when called.
      #                       the callable is called a request, and a boolean: when true, the user must regenerate a token, otherwise it
      #                       may probe for token freshness and return the same token.
      # :auth_header_type :: the authentication type to use in the "authorization" header value (i.e. "Bearer", "Digest"...)
      # :auth_header_expires_at :: timestamp at which the auth header will be discarded. should be a callable (like a proc)
      #                            receiving the request as an argument, and should return either a Time object, or an integer (UNIX time).
      # :auth_header_expires_in :: time (in seconds) since the first use of an auth header after which that header will be discarded.
      # :generate_auth_value_on_retry :: callable which returns whether the request should regenerate the auth_header_value
      #                                  when the request is retried (this option will only work if the session also loads the
      #                                  <tt>:retries</tt> plugin).
      module OptionsMethods
        def request_option_auth_header_value(value)
          value
        end

        def request_option_auth_header_type(value)
          value
        end

        def request_option_auth_header_expires_at(value)
          unless value.respond_to?(:call)
            value = Float(value)
            raise TypeError, "must be positive" unless value&.positive?
          end

          value
        end

        def request_option_auth_header_expires_in(value)
          value = Float(value)
          raise TypeError, "must be positive" unless value.positive?

          value
        end

        def option_generate_auth_value_on_retry(value)
          raise TypeError, "must be a callable" unless value.respond_to?(:call)

          value
        end
      end

      module InstanceMethods
        def initialize(*)
          super

          @auth_header_value = @auth_header_expires_at = nil
          @auth_header_regenerate = false
          @auth_header_value_mtx = Thread::Mutex.new
        end

        # returns a new session where requests will be authorized using +token+ (or what the +blk+ yields),
        # using +auth_header_type+ as header value prefix.
        def authorization(token = nil, auth_header_type: nil, &blk)
          with(auth_header_type: auth_header_type, auth_header_value: token || blk)
        end

        # returns a new session which call #authorize while setting <tt>"Bearer"</tt> as the +auth_header_type+.
        def bearer_auth(token = nil, &blk)
          authorization(token, auth_header_type: "Bearer", &blk)
        end

        # yields a block where authorization (if available) will be bypassed for the requests sent from
        # the calling thread (or fiber).
        def skip_auth_header
          previously_skipped = skip_auth_header_store.key?(self)
          skip_auth_header_store[self] = true
          yield
        ensure
          skip_auth_header_store.delete(self) unless previously_skipped
        end

        # resets authorization information.
        def reset_auth_header_value!
          @auth_header_value_mtx.synchronize do
            @auth_header_value = @auth_header_expires_at = nil
          end
        end

        private

        def send_request(request, *)
          request.skip_auth! if skip_auth_header?

          return super if request.auth_skipped? || request.authorized?

          begin
            auth_header_value = fetch_auth_header_value(request)
          rescue AuthHeaderValueError => e
            response = ErrorResponse.new(request, e)
            request.response = response
            request.emit_response(response)
            return
          end

          request.authorize(auth_header_value) if auth_header_value

          super
        end

        def fetch_auth_header_value(request)
          @auth_header_value_mtx.synchronize do
            try_invalidate_auth_header_value

            @auth_header_value ||= begin
              token = generate_auth_token(request, @auth_header_regenerate)
              @auth_header_regenerate = false
              set_auth_header_expires_at(request)
              token
            end
          end
        rescue StandardError => e
          raise AuthHeaderValueError, e.message, e.backtrace
        end

        def skip_auth_header?
          skip_auth_header_store.key?(self)
        end

        def try_invalidate_auth_header_value
          return unless (expires_at = @auth_header_expires_at)

          return if expires_at > Time.now.utc.to_i

          @auth_header_value = @auth_header_expires_at = nil
        end

        def generate_auth_token(request, should_regenerate)
          # @type ivar @options: authOptions
          return unless (auth_value = @options.auth_header_value)

          auth_value = auth_value.call(request, should_regenerate) if dynamic_auth_token?(auth_value)

          auth_value
        end

        def set_auth_header_expires_at(request)
          @auth_header_expires_at = if (expires_in = request.options.auth_header_expires_in)
            Time.now.to_i + expires_in
          elsif (expires_at = request.options.auth_header_expires_at)
            if expires_at.respond_to?(:call) && (expires_at = expires_at.call(request))
              expires_at = expires_at.to_f
              raise Error, "`:auth_header_expires_at` must be positive" unless expires_at.positive?

              expires_at
            end
          end
        end

        def dynamic_auth_token?(auth_header_value)
          auth_header_value&.respond_to?(:call)
        end

        def skip_auth_header_store
          Thread.current[:httpx_skip_auth_header] ||= {}.compare_by_identity
        end
      end

      module RequestMethods
        attr_reader :auth_token_value, :auth_header_value

        def initialize(*)
          super
          @auth_token_value = @auth_header_value = nil
          @auth_skipped = false
        end

        def authorized?
          !@auth_token_value.nil?
        end

        # whether the request is sent without authorization (see Session#skip_auth_header).
        def auth_skipped?
          @auth_skipped
        end

        def skip_auth!
          @auth_skipped = true
        end

        def unauthorize!
          return unless (auth_value = @auth_header_value)

          @headers.get("authorization").delete(auth_value)

          @auth_token_value = @auth_header_value = nil
        end

        def authorize(auth_value)
          # @type ivar @options: authOptions
          @auth_header_value = auth_value
          if (auth_type = @options.auth_header_type)
            @auth_header_value = "#{auth_type} #{@auth_header_value}"
          end

          @headers.add("authorization", @auth_header_value)

          @auth_token_value = auth_value
        end
      end

      module AuthRetries
        module InstanceMethods
          private

          def retryable_request?(request, response, options)
            # bubble up an auth error raised when the auth header logic was skipped.
            # (see Session#skip_auth_header)
            return false if request.auth_skipped? && auth_error?(response, options)

            super
          end

          # a request rejected for its credentials was not handled by the peer, so safe to retry;
          # unless its body is streamed and partly written.
          def request_not_fully_sent?(request, response, options)
            return super unless auth_error?(response, options)

            request.state == :idle || !request.body.unbounded_body?
          end

          def retryable_response?(response, options)
            auth_error?(response, options) || super
          end

          # inspect the cause for the auth header value and perform assertion there.
          def retryable_error?(ex, options)
            return super unless ex.is_a?(AuthHeaderValueError)

            super(ex.cause, options)
          end

          def prepare_to_retry(request, response, retry_after)
            # @type ivar @options: authRetriesOptions
            super

            return if request.auth_skipped?

            return unless auth_error?(response, request.options) ||
                          (@options.generate_auth_value_on_retry && @options.generate_auth_value_on_retry.call(response)) ||
                          (
                            (expires_at = @auth_header_expires_at) &&
                             expires_at < (Time.now.utc.to_i + (retry_after || 0))
                          )

            # discard the token, so that it's regenerated when the request is sent again, but only if
            # it's the first request from batch failing.
            #
            # otherwise, it means that the first request already passed here, so this request should
            # use whatever is generated for it.
            @auth_header_value_mtx.synchronize do
              if request.auth_token_value == @auth_header_value
                @auth_header_value = @auth_header_expires_at = nil
                @auth_header_regenerate = true
              end
            end

            request.unauthorize!
          end

          def when_to_retry(request, response, *)
            return super unless response.is_a?(Response)

            # retry immediately if authentication no longer valid.
            return if response.status == 401

            super
          end

          def auth_error?(response, options)
            response.is_a?(Response) && response.status == 401 && dynamic_auth_token?(options.auth_header_value)
          end
        end
      end

      module FollowRedirectsAuth
        module InstanceMethods
          private

          def redirect_request_headers(request, _redirect_uri, _options)
            super.tap do |headers|
              if (auth_value = request.auth_header_value) && headers.key?("authorization")
                auth_headers = headers.get("authorization")
                auth_headers.delete(auth_value)
                headers.delete("authorization") if auth_headers.empty?
              end
            end
          end
        end

        module RequestMethods
          protected

          def skip_same_origin_headers!
            super
            skip_auth!
          end
        end
      end
    end
    register_plugin :auth, Auth
  end
end
