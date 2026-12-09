# frozen_string_literal: true

require "test_helper"
require "support/http_helpers"

class Bug_1_9_3_Test < Minitest::Test
  include HTTPHelpers
  include FiberSchedulerTestHelpers

  # Reproduces https://github.com/HoneyryderChuck/httpx/issues/166,
  # where two requests from different fibers may trigger and must wait on a PING from their shared connection
  # to be ack'ed.
  def test_persistent_http2_fibers_sharing_connection_after_keep_alive_timeout
    start_test_servlet(TestHTTP2Server) do |server|
      uri = "#{server.origin}/"
      http = HTTPX.plugin(SessionWithPool)
                  .plugin(:persistent)
                  .with(
                    ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE },
                    timeout: { keep_alive_timeout: 1, request_timeout: 3 }
                  )
      results = []

      th = Thread.start do
        Thread.current.abort_on_exception = true

        Fiber.set_scheduler(TestFiberScheduler.new)
        Fiber.schedule { verify_status(http.get(uri), 200) }
        Fiber.set_scheduler(nil)

        sleep 2 # exhausts keep alive timeout

        Fiber.set_scheduler(TestFiberScheduler.new)
        2.times do
          Fiber.schedule do
            results << http.get(uri).status
          rescue StandardError => e
            results << e
          end
        end
        Fiber.set_scheduler(nil)
      end

      # in case of a busy-loop
      unless th.join(10)
        th.kill
        flunk "fibers sharing the connection did not complete (spinning?)"
      end

      assert results == [200, 200], "expected both fiber requests to succeed (got #{results})"
      assert http.connections.size == 1, "expected the connection to be reused (was #{http.connections.size})"
    ensure
      http&.close
    end
  end if Fiber.respond_to?(:set_scheduler)
end
