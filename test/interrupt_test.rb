# frozen_string_literal: true

require_relative "test_helper"

# propagate exceptions into a thread performing a request (via Thread#raise) must propagate.
class InterruptTest < Minitest::Test
  include HTTPHelpers

  class Interrupted < StandardError; end

  def test_interrupt_waiting_for_response
    start_test_servlet(UnresponsiveServer) do |server|
      HTTPX.plugin(SessionWithPool).plugin(:persistent).with(timeout: { request_timeout: 5 }).wrap do |session|
        error = interrupt_after(0.5) { session.get(server.origin) }
        assert error.is_a?(Interrupted), "expected the interrupt to propagate, got #{error.inspect}"

        assert session.connections.all?(&:closed?)
      end
    end
  end

  def test_interrupt_while_resolving
    start_test_servlet(SlowDNSServer, 5) do |dns|
      session = HTTPX.with(
        resolver_class: :native,
        resolver_options: { nameserver: [dns.nameserver], timeouts: [5] },
        timeout: { request_timeout: 10 }
      )
      error = interrupt_after(0.5) { session.get("http://slow-to-resolve.test/") }
      assert error.is_a?(Interrupted), "expected the interrupt to propagate, got #{error.inspect}"
    end
  end

  private

  def interrupt_after(delay, &blk)
    th = Thread.new(&blk)
    th.report_on_exception = false
    sleep(delay)
    th.raise(Interrupted, "interrupted")
    th.value
  rescue Interrupted => e
    e
  end
end
