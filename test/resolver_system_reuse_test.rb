# frozen_string_literal: true

require_relative "test_helper"

class ResolverSystemReuseTest < Minitest::Test
  include ResponseHelpers
  include HTTPX

  DUAL_STACK = [Socket::AF_INET6, Socket::AF_INET].freeze
  # closing after each response keeps persistent sessions from reusing a connection the server already dropped.
  RESPONSE = "HTTP/1.1 200 OK\r\n" \
             "Content-Length: 2\r\n" \
             "Connection: close\r\n\r\n" \
             "ok"

  # 127.0.0.1 has no AF_INET6 answer, the query for that family is never answered.
  def test_system_resolver_resolves_origins_requested_together
    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server1|
      start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server2|
        responses = session.get("#{server1.origin}/", "#{server2.origin}/")

        responses.each do |response|
          verify_status(response, 200)
        end
      end
    end
  end

  # "localhost" answers for both families (127.0.0.1 and ::1, hence the dual stack servers), while "127.0.0.1" answers
  # for one only; the family with no answer must not hold back the resolutions which follow.
  def test_system_resolver_resolves_origins_requested_in_sequence
    skip "localhost does not resolve to both ip families" unless localhost_dual_stack?
    skip_unless_bindable("::")

    start_test_servlet(CannedResponseServer, "::", RESPONSE) do |server1|
      start_test_servlet(CannedResponseServer, "::", RESPONSE) do |server2|
        skip "a '::' bind does not accept ipv4 connections" unless accepts_ipv4?(server1.port)

        begin
          http = session.plugin(:persistent)

          [["localhost", server1], ["127.0.0.1", server2], ["localhost", server1], ["127.0.0.1", server2]].each do |host, server|
            response = http.get("http://#{host}:#{server.port}/")

            verify_status(response, 200)
          end
        ensure
          http.close
        end
      end
    end
  end


  private

  def accepts_ipv4?(port)
    TCPSocket.new("127.0.0.1", port).close
    true
  rescue SystemCallError
    false
  end

  def localhost_dual_stack?
    Addrinfo.getaddrinfo("localhost", nil, Socket::AF_UNSPEC, Socket::SOCK_STREAM).map(&:afamily).uniq.size > 1
  rescue SocketError
    false
  end

  def session
    HTTPX.with(
      resolver_class: :system,
      resolver_options: { cache: false },
      ip_families: DUAL_STACK,
      timeout: { request_timeout: 2 }
    )
  end

  def skip_unless_bindable(host)
    TCPServer.new(host, 0).close
  rescue SystemCallError, SocketError
    skip "#{host} is not available"
  end
end
