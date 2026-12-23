# frozen_string_literal: true

require_relative "test_helper"

# the system resolver closes itself once the connections it was resolving are done, and the same instance
# is then used again for the next connection (other origins, redirects, alt-svc...).
class ResolverSystemReuseTest < Minitest::Test
  DUAL_STACK = [Socket::AF_INET6, Socket::AF_INET].freeze

  def setup
    @servers = []
    @acceptors = []
  end

  def teardown
    @servers.each(&:close)
    @acceptors.each do |acceptor|
      acceptor.join(1) || acceptor.kill
    end
  end

  # 127.0.0.1 has no AF_INET6 answer, the query for that family is never answered.
  def test_system_resolver_resolves_origins_requested_together
    port1 = start_server("127.0.0.1")
    port2 = start_server("127.0.0.1")

    responses = session.get("http://127.0.0.1:#{port1}/", "http://127.0.0.1:#{port2}/")

    responses.each do |response|
      raise response.error if response.is_a?(HTTPX::ErrorResponse)

      assert_equal 200, response.status
    end
  end

  # "localhost" answers for both families (127.0.0.1 and ::1, hence the dual stack servers), while "127.0.0.1" answers
  # for one only; the family with no answer must not hold back the resolutions which follow.
  def test_system_resolver_resolves_origins_requested_in_sequence
    skip "localhost does not resolve to both ip families" unless localhost_dual_stack?

    port1 = start_server("::")
    port2 = start_server("::")
    skip "a '::' bind does not accept ipv4 connections" unless accepts_ipv4?(port1)

    http = session.plugin(:persistent)

    [["localhost", port1], ["127.0.0.1", port2], ["localhost", port1], ["127.0.0.1", port2]].each do |host, port|
      response = http.get("http://#{host}:#{port}/")

      raise response.error if response.is_a?(HTTPX::ErrorResponse)

      assert_equal 200, response.status
    end
  end

  # a lookup which fails (or times out) for a connection must not leave queries of that connection behind,
  # or the next connection would never get to be resolved.
  def test_system_resolver_clears_queries_of_failed_lookup
    resolver = build_resolver
    latch = Queue.new
    resolver.define_singleton_method(:__addrinfo_resolve) do |host, _scheme|
      raise Resolv::ResolvError, "no address for #{host}" if host == "failing.test"

      latch.pop
    end
    answered = track_answers(resolver)
    failing = build_connection("failing.test")
    pending = build_connection("pending.test")
    resolver.instance_variable_get(:@connections).push(failing, pending)

    resolver.__send__(:transition, :open)
    resolver.instance_variable_get(:@queries).push([Socket::AF_INET6, failing], [Socket::AF_INET, failing])
    resolver.__send__(:async_resolve, failing, "failing.test", "http")
    2.times { answered.pop }

    resolver.__send__(:consume)

    assert_equal [pending], resolver.instance_variable_get(:@queries).map(&:last).uniq
  ensure
    latch << :done if latch
    resolver.__send__(:transition, :closed) if resolver
  end

  # a lookup started before the resolver was closed and reopened must not answer through the new pipe.
  def test_system_resolver_ignores_answers_of_a_previous_round
    resolver = build_resolver
    latch = Queue.new
    resolver.define_singleton_method(:__addrinfo_resolve) do |_host, _scheme|
      latch.pop
      [Addrinfo.tcp("127.0.0.1", 80)]
    end
    answered = track_answers(resolver)
    connection = build_connection("example.test")

    resolver.__send__(:transition, :open)
    resolver.__send__(:async_resolve, connection, "example.test", "http")

    resolver.__send__(:transition, :closed)
    resolver.__send__(:transition, :open)
    latch << :go
    answered.pop

    assert_empty resolver.instance_variable_get(:@ips)
    assert_equal :wait_readable, resolver.instance_variable_get(:@pipe_read).read_nonblock(1, exception: false)
  ensure
    resolver.__send__(:transition, :closed) if resolver
  end

  private

  def accepts_ipv4?(port)
    TCPSocket.new("127.0.0.1", port).close
    true
  rescue SystemCallError
    false
  end

  # makes the resolver tell when a lookup thread is done answering, so tests need not poll threads.
  def track_answers(resolver)
    answered = Queue.new
    resolver.define_singleton_method(:notify) do |*args|
      super(*args)
      answered << true
    end
    answered
  end

  def localhost_dual_stack?
    Addrinfo.getaddrinfo("localhost", nil, Socket::AF_UNSPEC, Socket::SOCK_STREAM).map(&:afamily).uniq.size > 1
  rescue SocketError
    false
  end

  def build_resolver
    HTTPX::Resolver::System.new(HTTPX::Options.new(resolver_class: :system, resolver_options: { cache: false }))
  end

  # a real connection (never connected), as the resolver only reads its peer, origin, options and state.
  def build_connection(host)
    connection = HTTPX::Connection.new(URI("http://#{host}"), HTTPX::Options.new(ip_families: DUAL_STACK))
    connection.define_singleton_method(:connecting?) { true }
    connection.define_singleton_method(:handle_connect_error) { |_error| nil }
    connection
  end

  def session
    HTTPX.with(resolver_class: :system, resolver_options: { cache: false }, ip_families: DUAL_STACK,
               timeout: { request_timeout: 2 })
  end

  # starts a loopback http/1.1 server, returns its port.
  def start_server(host)
    server = begin
      TCPServer.new(host, 0)
    rescue SystemCallError, SocketError
      skip "#{host} is not available"
    end
    @servers << server
    @acceptors << Thread.start do
      loop do
        Thread.start(server.accept) do |sock|
          nil while (line = sock.gets) && line != "\r\n"
          # closing after each response keeps persistent sessions from reusing a connection the server already dropped.
          sock.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        rescue SystemCallError, IOError
          nil
        ensure
          sock.close
        end
      end
    rescue IOError
      nil
    end
    server.addr[1]
  end
end
