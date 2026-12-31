# frozen_string_literal: true

module HTTPX
  class InsecureRedirectError < Error
  end

  module Plugins
    #
    # This plugin adds support for automatically following redirect (status 30X) responses.
    #
    # It has a default upper bound of followed redirects (see *MAX_REDIRECTS* and the *max_redirects* option),
    # after which it will return the last redirect response. It will **not** raise an exception.
    #
    # It doesn't follow insecure redirects (https -> http) by default (see *follow_insecure_redirects*).
    #
    # It doesn't propagate credential headers ("Authorization" and "Cookie") to redirects to a different origin
    # than the one of the first request (see *allow_auth_to_other_origins*) to override.
    #
    # It allows customization of when to redirect via the *redirect_on* callback option).
    #
    # https://gitlab.com/os85/httpx/wikis/Follow-Redirects
    #
    module FollowRedirects
      MAX_REDIRECTS = 3
      REDIRECT_STATUS = (300..399).freeze
      REQUEST_BODY_HEADERS = %w[transfer-encoding content-encoding content-type content-length content-language content-md5 trailer].freeze

      using URIExtensions

      # adds support for the following options:
      #
      # :max_redirects :: max number of times a request will be redirected (defaults to <tt>3</tt>).
      # :follow_insecure_redirects :: whether redirects to an "http://" URI, when coming from an "https//", are allowed
      #                               (defaults to <tt>false</tt>).
      # :allow_auth_to_other_origins :: whether credential headers ("Authorization" and "Cookie") are propagated on redirection
      #                                 to other origins (defaults to <tt>false</tt>).
      # :redirect_on :: optional callback which receives the redirect location and can halt the redirect chain if it returns <tt>false</tt>.
      module OptionsMethods
        private

        def request_option_max_redirects(value)
          num = Integer(value)
          raise TypeError, "must be positive" if num.negative?

          num
        end

        def request_option_follow_insecure_redirects(value)
          value
        end

        def request_option_allow_auth_to_other_origins(value)
          value
        end

        def request_option_redirect_on(value)
          raise TypeError, "must be callable" unless value.respond_to?(:call)

          value
        end
      end

      module InstanceMethods
        # returns a session with the <tt>:max_redirects</tt> option set to +n+.
        def max_redirects(n)
          with(max_redirects: n.to_i)
        end

        private

        # the request inflight is the last of the redirect chain.
        def abort_request(request, error)
          super(request.redirect_request, error)
        end

        def fetch_response(request, selector, options)
          redirect_request = request.redirect_request
          response = super(redirect_request, selector, options)
          return unless response

          max_redirects = redirect_request.max_redirects

          return response unless response.is_a?(Response) &&
                                 # it's a redirect response with location
                                 REDIRECT_STATUS.include?(response.status) &&
                                 response.headers.key?("location") &&
                                 # maximum number of redirects hasn't been reached yet
                                 max_redirects.positive?

          redirect_uri = __get_location_from_response(response)

          if options.redirect_on
            redirect_allowed = options.redirect_on.call(redirect_uri)
            return response unless redirect_allowed
          end

          # build redirect request
          request_body = redirect_request.body
          redirect_method = "GET"
          redirect_params = {}

          if response.status == 305 && options.respond_to?(:proxy)
            request_body.rewind
            # The requested resource MUST be accessed through the proxy given by
            # the Location field. The Location field gives the URI of the proxy.
            redirect_headers = redirect_request_headers(redirect_request, redirect_request.uri, options)
            redirect_options = options.merge(headers: redirect_headers,
                                             proxy: { uri: redirect_uri },
                                             max_redirects: max_redirects - 1)

            redirect_params[:body] = request_body
            redirect_uri = redirect_request.uri
            options = redirect_options
          else
            redirect_headers = redirect_request_headers(request, redirect_uri, options)
            redirect_opts = Hash[options]
            redirect_params[:max_redirects] = max_redirects - 1

            if response.status == 307 && !request_body.empty?
              # The method and the body of the original request are reused to perform the redirected request.
              redirect_method = redirect_request.verb
              request_body.rewind
              redirect_params[:body] = request_body
            else
              # redirects are **ALWAYS** GET, so remove body-related headers (which may come from the root request).
              REQUEST_BODY_HEADERS.each do |h|
                redirect_headers.delete(h)
              end
            end

            options = options.class.new(redirect_opts.merge(headers: redirect_headers.to_h))
          end

          redirect_uri = Utils.to_uri(redirect_uri)

          if !options.follow_insecure_redirects &&
             response.uri.scheme == "https" &&
             redirect_uri.scheme == "http"
            error = InsecureRedirectError.new(redirect_uri.to_s)
            error.set_backtrace(caller)
            return ErrorResponse.new(request, error)
          end

          redirect_request = build_request(redirect_method, redirect_uri, redirect_params, options)

          request.redirect_request = redirect_request

          redirect_after = response.headers["retry-after"]

          # Servers send the "Retry-After" header field to indicate how long the
          # user agent ought to wait before making a follow-up request.
          # When sent with any 3xx (Redirection) response, Retry-After indicates
          # the minimum time that the user agent is asked to wait before issuing
          # the redirected request.
          #
          # invalid values are ignored.
          redirect_after &&= Utils.parse_retry_after(redirect_after)

          if redirect_after
            retry_start = Utils.now
            redirect_request.log { "redirecting after #{redirect_after} secs..." }
            selector.after(redirect_after) do
              if (response = request.response)
                response.finish!
                redirect_request.response = response
                # request has terminated abruptly meanwhile
                redirect_request.emit_response(response)
              else
                redirect_request.log { "redirecting (elapsed time: #{Utils.elapsed_time(retry_start)})!!" }
                send_request(redirect_request, selector, options)
              end
            end
          else
            send_request(redirect_request, selector, options)

            # recalling itself, in case an error was triggered by the above, and we can
            # verify retriability again.
            return fetch_response(redirect_request, selector, options)
          end
          nil
        end

        # returns the headers to be used in the next hop of the redirect chain +request+ is part of.
        # They're based on the headers of the first request of the chain.
        #
        # (credential headers are dropped in RequestMethods#redirect_request=, if the next hop leaves the origin)
        def redirect_request_headers(request, _redirect_uri, _options)
          root_request = request.root_request || request

          root_request.headers.dup
        end

        # :nodoc:
        def __get_location_from_response(response)
          location_uri = URI(response.headers["location"]) #: http_uri
          location_uri = response.uri.merge(location_uri) if location_uri.relative?
          location_uri #: http_uri
        end
      end

      module RequestMethods
        # returns the top-most original HTTPX::Request from the redirect chain
        attr_accessor :root_request

        def initialize(*)
          super
          @redirect_request = @root_request = nil
          @left_origin = false
        end

        def initialize_dup(orig)
          super
          @redirect_request = nil
        end

        def on_response_arrived=(cb)
          @redirect_request.on_response_arrived = cb if @redirect_request

          super
        end

        # returns the follow-up redirect request, or itself
        def redirect_request
          @redirect_request || self
        end

        # whether this request is part of a redirect chain which has left the origin of its first request.
        def left_origin?
          @left_origin
        end

        # sets the follow-up redirect request.
        #
        # if it leaves the origin of the redirect chain, credential headers ("authorization" and "cookie") are
        # removed from it, unless the <tt>:allow_auth_to_other_origins</tt> option is set.
        def redirect_request=(req)
          previous_request = redirect_request
          @redirect_request = req
          req.root_request = @root_request || self
          req.left_origin = previous_request.left_origin? || origin != req.origin
          req.on_response_arrived = @on_response_arrived
          @response = nil

          req.skip_same_origin_headers! if req.left_origin? && !req.options.allow_auth_to_other_origins
        end

        def response
          return super unless @redirect_request && @response.nil?

          @redirect_request.response
        end

        def response=(response)
          return super unless @redirect_request && @response.nil? # rubocop:disable Lint/ReturnInVoidContext

          @redirect_request.response = response
        end

        def emit_response(response)
          return super unless @redirect_request && @response.nil?

          @redirect_request.emit_response(response)
        end

        def max_redirects
          # @type ivar @options: followRedirectsOptions
          @options.max_redirects || MAX_REDIRECTS
        end

        protected

        attr_writer :left_origin

        def skip_same_origin_headers!
          @headers.delete("authorization")
          @headers.delete("cookie")
        end
      end

      module ConnectionMethods
        private

        def set_request_request_timeout(request)
          return unless request.root_request.nil?

          super
        end
      end
    end
    register_plugin :follow_redirects, FollowRedirects
  end
end
