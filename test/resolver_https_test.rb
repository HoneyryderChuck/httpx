# frozen_string_literal: true

require "socket"
require_relative "test_helper"

class ResolverHTTPSTest < Minitest::Test
  include ResponseHelpers
  include HTTPX

  def test_doh_server_which_never_answers_is_a_resolve_error
    server = TCPServer.new("127.0.0.1", 0)
    accepted = Thread.start { loop { server.accept } }
    response = HTTPX.get(
      "http://doh-target.test/",
      resolver_class: :https,
      resolver_options: { uri: "https://127.0.0.1:#{server.addr[1]}/dns-query", cache: false, timeouts: [1] }
    )

    verify_error_response(response, HTTPX::ResolveError)
  ensure
    accepted&.kill
    server&.close
  end
end
