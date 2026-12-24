# frozen_string_literal: true

require_relative "test_helper"

class ResolverSystemFiberTest < Minitest::Test
  include FiberSchedulerTestHelpers
  include ResponseHelpers

  RESPONSE = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"

  def test_system_resolver_with_persistent_plugin
    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      http = session_with_stubbed_system_resolver(:persistent) { [Addrinfo.tcp("127.0.0.1", 0)] }

      response = http.get("http://a.test:#{server.port}/")
      verify_status(response, 200)
    ensure
      http&.close
    end
  end

  def test_system_resolver_fiber_retries_and_fails
    skip "needs a fiber scheduler" unless Fiber.respond_to?(:set_scheduler) && RUBY_VERSION >= "3.2.0"

    attempts = Hash.new(0)
    http = session_with_stubbed_system_resolver(:fiber_concurrency, timeouts: [0.2, 5]) do |host|
      attempts[host] += 1
      sleep 1 if host == "slow.test" && attempts[host] == 1
      raise SocketError, "no address for #{host}" if host == "fail.test"

      [Addrinfo.tcp("127.0.0.1", 0)]
    end

    start_test_servlet(CannedResponseServer, "127.0.0.1", RESPONSE) do |server|
      slow = failure = nil

      with_test_fiber_scheduler do
        Fiber.schedule { slow = http.get("http://slow.test:#{server.port}/") }
        Fiber.schedule { sleep 0.5 }
      end
      with_test_fiber_scheduler do
        Fiber.schedule { failure = http.get("http://fail.test:#{server.port}/") }
      end

      verify_status(slow, 200)
      assert_equal 2, attempts["slow.test"]
      verify_error_response(failure, HTTPX::ResolveError)
    end
  ensure
    http&.close
  end

  private

  # replaces the lookup with +lookup+.
  def session_with_stubbed_system_resolver(*plugins, timeouts: HTTPX::Resolver::RESOLVE_TIMEOUT, &lookup)
    stub = Module.new do
      const_set(:ResolverSystemMethods, Module.new do
        define_method(:__addrinfo_resolve) { |host, _scheme, *| lookup.call(host) }
      end)
    end

    plugins.inject(HTTPX) { |session, plugin| session.plugin(plugin) }
           .plugin(stub)
           .with(resolver_class: :system, resolver_options: { cache: false, timeouts: timeouts }, ip_families: [Socket::AF_INET])
  end
end
