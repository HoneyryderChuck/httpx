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
  IPV4 = Addrinfo.tcp("127.0.0.1", 0)
  IPV6 = Addrinfo.tcp("::1", 0)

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

  def test_system_resolver_failed_lookup_does_not_repeat_pending_lookups
    lookups = []
    http = session_with_stubbed_system_resolver(lookups) do |host|
      sleep 0.1
      raise SocketError, "no address for #{host}" if host == "fail.test"

      [IPV4]
    end

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      failed, resolved = http.get(*urls(server, "fail.test", "ok.test"))

      assert_kind_of ResolveError, failed.error
      assert_equal "no address for fail.test", failed.error.message
      verify_status(resolved, 200)
      assert_equal %w[fail.test ok.test], lookups.sort
    end
  ensure
    http.close
  end

  def test_system_resolver_dual_stack_lookup_resolves_each_origin_once
    skip_unless_bindable("::1")

    lookups = []
    http = session_with_stubbed_system_resolver(lookups) do
      sleep 0.1
      [IPV6, IPV4]
    end

    start_test_servlet(CannedResponseServer, "::1", RESPONSE) do |server|
      responses = http.get(*urls(server, "a.test", "b.test"))

      responses.each { |response| verify_status(response, 200) }
      assert_equal %w[a.test b.test], lookups.sort
    end
  ensure
    http.close
  end

  def test_system_resolver_instant_lookup_failure_is_a_response_error
    http = session_with_stubbed_system_resolver { raise SocketError, "no address" }

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      response = http.get("http://fail.test:#{server.port}/")

      verify_error_response(response, ResolveError)
    end
  ensure
    http.close
  end

  def test_system_resolver_no_address_for_requested_families_is_a_resolve_error
    http = session_with_stubbed_system_resolver(ip_families: [Socket::AF_INET], timeouts: [5]) { [IPV6] }

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      response = http.get("http://a.test:#{server.port}/")

      verify_error_response(response, ResolveError)
    end
  ensure
    http.close
  end

  def test_system_resolver_answered_lookup_does_not_time_out_the_next_one
    lookups = []
    http = session_with_stubbed_system_resolver(lookups, timeouts: [0.4, 5]) do |host|
      sleep 1 if host == "b.test" && lookups.count("b.test") == 1
      [IPV4]
    end

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      responses = http.get(*urls(server, "a.test", "b.test"))

      responses.each { |response| verify_status(response, 200) }
      assert_equal %w[a.test b.test b.test], lookups.sort
    end
  ensure
    http.close
  end

  def test_system_resolver_retries_while_the_timed_out_lookup_cannot_be_interrupted
    lookups = []
    http = session_with_stubbed_system_resolver(lookups, timeouts: [0.2, 5]) do
      # a lookup stuck in getaddrinfo (before ruby 3.3) only dies once it returns
      Thread.handle_interrupt(Object => :never) { sleep 0.5 } if lookups.size == 1
      [IPV4]
    end

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      response = http.get("http://a.test:#{server.port}/")
      verify_status(response, 200)
      assert_equal 2, lookups.size
    end
  ensure
    http.close
  end

  def test_system_resolver_timeout_only_fails_the_slow_origin
    http = session_with_stubbed_system_resolver(timeouts: [0.2]) do |host|
      sleep 2 if host == "slow.test"
      [IPV4]
    end

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      slow, resolved = http.get(*urls(server, "slow.test", "ok.test"))

      verify_error_response(slow, ResolveTimeoutError)
      assert_equal 0.2, slow.error.timeout
      assert_equal "Timed out while resolving slow.test", slow.error.message
      verify_status(resolved, 200)
    end
  ensure
    http.close
  end

  def test_system_resolver_times_out_every_origin_after_all_its_attempts
    lookups = []
    http = session_with_stubbed_system_resolver(lookups, timeouts: [0.1, 0.1]) do
      sleep 2
      [IPV4]
    end

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      responses = http.get(*urls(server, "a.test", "b.test", "c.test"))

      responses.each { |response| verify_error_response(response, ResolveTimeoutError) }
      assert_equal %w[a.test a.test b.test b.test c.test c.test], lookups.sort
    end
  ensure
    http.close
  end

  def test_system_resolver_tries_ipv6_before_ipv4
    skip_unless_bindable("::1")

    http = session_with_stubbed_system_resolver { [IPV4, IPV6] }

    start_test_servlet(CannedResponseServer, "::1", RESPONSE) do |server|
      response = http.get("http://a.test:#{server.port}/")
      verify_status(response, 200)
    end
  ensure
    http.close
  end

  # a.test and b.test would reach the same server, if the address of the one was handed to the other.
  def test_system_resolver_each_origin_gets_its_own_answer
    skip_unless_bindable("::1")

    http = session_with_stubbed_system_resolver { |host| host == "a.test" ? [IPV4] : [IPV6] }

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE.sub("ok", "v4")) do |server4|
      start_test_servlet(CannedResponseServer, "::1", RESPONSE.sub("ok", "v6")) do |server6|
        v4, v6 = http.get("http://a.test:#{server4.port}/", "http://b.test:#{server6.port}/")

        assert_equal %w[v4 v6], [v4.to_s, v6.to_s]
      end
    end
  ensure
    http&.close
  end

  # without ip_families, an address of a family the host doesn't seem to support is still tried
  # (i.e. ::1 in a host without ipv6 connectivity).
  def test_system_resolver_tries_unsupported_family_unless_ip_families_is_set
    skip_unless_bindable("::1")

    http = session_with_stubbed_system_resolver(ip_families: nil, supported_ip_families: [Socket::AF_INET]) { [IPV6] }

    start_test_servlet(CannedResponseServer, "::1", RESPONSE) do |server|
      response = http.get("http://a.test:#{server.port}/")
      verify_status(response, 200)
    end
  ensure
    http&.close
  end

  def test_system_resolver_aborted_request_kills_its_lookup
    interrupted = Queue.new
    http = session_with_stubbed_system_resolver(timeouts: [30]) do
      sleep 5
    ensure
      interrupted << true
    end

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      main = Thread.current
      Thread.start { sleep 0.2 and main.raise(Interrupt) }
      assert_raises(Interrupt) { http.get("http://a.test:#{server.port}/") }
      assert Timeout.timeout(2) { interrupted.pop }
    end
  ensure
    http&.close
  end

  # connections to the first address are refused, the next one is tried.
  def test_system_resolver_tries_the_next_address_when_the_first_one_refuses
    skip_unless_bindable("::1")
    skip "a refused connect is not reported on retry" unless refused_connect_raises_on_retry?

    http = session_with_stubbed_system_resolver { [IPV6, IPV4] }

    # nothing listens on ::1 at this port.
    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      response = http.get("http://a.test:#{server.port}/")
      verify_status(response, 200)
    end
  ensure
    http&.close
  end

  def test_system_resolver_ssrf_filter_applies_to_every_address
    http = session_with_stubbed_system_resolver { [IPV6, IPV4] }.plugin(:ssrf_filter).with(safe_private_ranges: %w[127.0.0.1])

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      response = http.get("http://a.test:#{server.port}/")
      # ::1 is tried first, unless it was filtered out
      verify_status(response, 200)
    end
  ensure
    http.close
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

  def urls(server, *hosts)
    hosts.map { |host| "http://#{host}:#{server.port}/" }
  end

  def session_with_stubbed_system_resolver(
    lookups = [],
    ip_families: DUAL_STACK,
    supported_ip_families: nil,
    timeouts: Resolver::RESOLVE_TIMEOUT, &lookup
  )
    resolver = Class.new(Resolver::System) do
      define_method(:__addrinfo_resolve) do |host, _scheme, *|
        lookups << host
        lookup.call(host)
      end

      if supported_ip_families
        define_method(:supported_ip_families) { supported_ip_families }
        private(:supported_ip_families)
      end
    end

    HTTPX.with(
      resolver_class: resolver,
      resolver_options: { cache: false, timeouts: timeouts },
      ip_families: ip_families
    )
  end

  def session
    HTTPX.with(
      resolver_class: :system,
      resolver_options: { cache: false },
      ip_families: DUAL_STACK,
      timeout: { request_timeout: 2 }
    )
  end

  # linux reports a refused connection when the connect is retried, which is when the connection tries the next
  # address. macOS reports it when the socket is read from, where the connection can't recover.
  def refused_connect_raises_on_retry?
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    address = Socket.sockaddr_in(port, "127.0.0.1")
    socket = Socket.new(:INET, :STREAM)
    socket.connect_nonblock(address, exception: false)
    socket.wait_writable(1)
    socket.connect_nonblock(address)
    false
  rescue Errno::ECONNREFUSED
    true
  rescue SystemCallError
    false
  ensure
    socket&.close
  end

  def skip_unless_bindable(host)
    TCPServer.new(host, 0).close
  rescue SystemCallError, SocketError
    skip "#{host} is not available"
  end
end
