# frozen_string_literal: true

require "test_helper"
require "support/http_helpers"

class Bug_1_9_1_Test < Minitest::Test
  include HTTPHelpers

  # fails a pending request (the last one sent) from within #fetch_response of another one (the first
  # one sent), i.e. outside of the selector loop, the same way an immediate retry would, when it fails
  # every request sharing a connection.
  module FailOtherRequestOnFetch
    module InstanceMethods
      def initialize(*)
        @sent_requests = []
        @failed_other = false
        super
      end

      private

      def send_request(request, *)
        @sent_requests << request unless @sent_requests.include?(request)

        super
      end

      def fetch_response(request, *)
        response = super

        if response && !@failed_other && request.equal?(@sent_requests.first)
          @failed_other = true

          @sent_requests.last.handle_error(HTTPX::Error.new("failed outside of the selector loop"))
        end

        response
      end
    end
  end

  def test_session_collects_responses_emitted_outside_the_selector_loop
    start_test_servlet(SlowResponseServer, response_delay: 0) do |fast_server|
      start_test_servlet(SlowResponseServer, response_delay: 2) do |slow_server|
        http = HTTPX.plugin(FailOtherRequestOnFetch)

        fast_response, slow_response = http.get("#{fast_server.origin}/", "#{slow_server.origin}/")

        verify_status(fast_response, 200)
        verify_error_response(slow_response, /failed outside of the selector loop/)
      end
    end
  end
end
