# frozen_string_literal: true

module HTTPX
  module Plugins
    #
    # This plugin adds support for retrying requests when the request is rate limited or unavailable.
    #
    # https://gitlab.com/os85/httpx/wikis/Rate-Limiter
    #
    module RateLimiter
      RATE_LIMIT_CODES = [429, 503].freeze

      class << self
        def load_dependencies(klass)
          klass.plugin(:retries)
        end

        def extra_options(options)
          options.merge(rate_limit_http_status_codes: RATE_LIMIT_CODES)
        end
      end

      # adds support for the following options:
      #
      # :max_retry_after :: maximum number of seconds the "retry-after" header may ask to wait for; when longer,
      #                     the response is returned instead.
      # :rate_limit_http_status_codes :: HTTP status codes of responses which are retried as rate-limited
      #                                  (defaults to <tt>[429, 503]</tt>).
      module OptionsMethods
        private

        def request_option_rate_limit_http_status_codes(value)
          raise TypeError, "must be a list of status codes" unless value.respond_to?(:map)

          value.map { |code| Integer(code) }.freeze
        end

        def request_option_max_retry_after(value)
          value = Float(value)
          raise TypeError, "must be positive" unless value.positive?

          value
        end
      end

      module InstanceMethods
        private

        def retryable_response?(response, options)
          return super unless response.is_a?(Response)

          return false if retry_after_exceeded?(response, options)

          rate_limit_error?(response, options) || super
        end

        # whether the peer-sent "retry-after" from +response+ exceeds the maximum allowed.
        def retry_after_exceeded?(response, options)
          return false unless (max_retry_after = options.max_retry_after)

          retry_after = response_retry_after(response)

          !retry_after.nil? && retry_after > max_retry_after
        end

        # period after which the response should be retried.
        def response_retry_after(response)
          response.retry_after
        end

        def rate_limit_error?(response, options)
          options.rate_limit_http_status_codes.include?(response.status)
        end

        # Servers send the "Retry-After" header field to indicate how long the
        # user agent ought to wait before making a follow-up request.  When
        # sent with a 503 (Service Unavailable) response, Retry-After indicates
        # how long the service is expected to be unavailable to the client.
        # When sent with any 3xx (Redirection) response, Retry-After indicates
        # the minimum time that the user agent is asked to wait before issuing
        # the redirected request.
        #
        def when_to_retry(_, response, *)
          return super unless response.is_a?(Response)

          response_retry_after(response) || super
        end
      end

      module ResponseMethods
        # the "retry-after" header value from +response+, in seconds (invalid values are ignored).
        def retry_after
          retry_after = @headers["retry-after"]

          retry_after && Utils.parse_retry_after(retry_after)
        end
      end
    end

    register_plugin :rate_limiter, RateLimiter
  end
end
