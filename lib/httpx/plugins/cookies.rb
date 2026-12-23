# frozen_string_literal: true

require "forwardable"

module HTTPX
  module Plugins
    #
    # This plugin implements a persistent cookie jar for the duration of a session.
    #
    # https://gitlab.com/os85/httpx/wikis/Cookies
    #
    module Cookies
      def self.subplugins
        {
          follow_redirects: FollowRedirectsCookies,
        }
      end

      def self.load_dependencies(*)
        require "httpx/plugins/cookies/jar"
        require "httpx/plugins/cookies/cookie"
        require "httpx/plugins/cookies/set_cookie_parser"
      end

      module InstanceMethods
        extend Forwardable

        def_delegator :@options, :cookies

        def initialize(options = {}, &blk)
          super({ cookies: Jar.new }.merge(options), &blk)
        end

        def wrap
          # @type ivar @options: cookiesOptions
          return super unless block_given?

          super do |session|
            options = @options
            @options = @options.merge(cookies: @options.cookies.dup)
            begin
              yield session
            ensure
              @options = options
            end
          end
        end

        def build_request(*)
          request = super #: cookiesRequest
          set_request_cookies(request)
          request
        end

        # factory method to return a Jar to the user, which can then manipulate
        # externally to the session.
        def make_jar(...)
          Jar.new(...)
        end

        private

        # sets the "cookie" header of +request+ with the cookies from the jar which can be sent to its URI.
        def set_request_cookies(request)
          request.headers.set_cookie(request.options.cookies[request.uri])
        end

        def set_request_callbacks(request)
          # @type ivar @options: cookiesOptions
          super
          request.on(:response) do |response|
            next unless response && response.respond_to?(:headers) && (set_cookie = response.headers["set-cookie"])

            log { "cookies: set-cookie is over #{Cookie::MAX_LENGTH}" } if set_cookie.bytesize > Cookie::MAX_LENGTH

            @options.cookies.parse(set_cookie, response.uri)
          end
        end
      end

      module HeadersMethods
        # adds the "cookie" header for +cookies+, and returns its value (or nil, if there are no cookies).
        def set_cookie(cookies)
          return if cookies.empty?

          header_value = cookies.sort.join("; ")

          add("cookie", header_value)

          header_value
        end
      end

      # The cookies of each request of the redirect chain are calculated from the jar, for its URI.
      # Cookies set by the caller (via the "cookie" header of the first request, or stored in the jar
      # without a domain, i.e. via the +:cookies+ option) are not sent once the redirect chain leaves the
      # origin of the first request (unless the +:allow_auth_to_other_origins+ option is set).
      module FollowRedirectsCookies
        module InstanceMethods
          private

          def set_request_cookies(request)
            request.jar_cookie_header = super
          end

          def redirect_request_headers(*)
            super.tap do |headers|
              headers.delete("cookie")
            end
          end
        end

        module RequestMethods
          # the "cookie" header value set from the session's cookie jar, if any.
          attr_accessor :jar_cookie_header

          def initialize(*)
            super
            @jar_cookie_header = nil
          end

          def redirect_request=(req)
            previous_request = redirect_request

            super

            cookies = req.options.cookies[req.uri]

            if !req.left_origin? || req.options.allow_auth_to_other_origins
              req.headers.delete("cookie")
              # only set cookies from the previous request which weren't explicitly set by the user (via the `:cookis`) option.
              (previous_request.headers.get("cookie") - [previous_request.jar_cookie_header]).each do |cookie|
                req.headers.add("cookie", cookie)
              end
            else
              cookies = cookies.reject { |ck| ck.domain.nil? }
            end

            req.jar_cookie_header = req.headers.set_cookie(cookies)
          end
        end
      end

      # adds support for the following options:
      #
      # :cookies :: cookie jar for the session (can be a Hash, an Array, an instance of HTTPX::Plugins::Cookies::CookieJar)
      module OptionsMethods
        private

        def option_headers(*)
          value = super

          merge_cookie_in_jar(value.delete("cookie"), @cookies) if defined?(@cookies) && value.key?("cookie")

          value
        end

        def request_option_cookies(value)
          jar = value.is_a?(Jar) ? value : Jar.new(value)

          merge_cookie_in_jar(@headers.delete("cookie"), jar) if defined?(@headers) && @headers.key?("cookie")

          jar
        end

        def merge_cookie_in_jar(cookies, jar)
          cookies.each do |ck|
            ck.split(/ *; */).each do |cookie|
              name, value = cookie.split("=", 2)
              jar.set(name, value)
            end
          end
        end
      end
    end
    register_plugin :cookies, Cookies
  end
end
