# frozen_string_literal: true

require "test_helper"
require "support/http_helpers"

# Reproduces https://github.com/HoneyryderChuck/httpx/issues/167
class Bug_1_9_4_Test < Minitest::Test
  include HTTPHelpers
  include FiberSchedulerTestHelpers

  # forces the fiber woken up by the PING ack, which it did not process, to read from the socket only after the
  # peer responded to the requests sent by the fiber which did.
  module DelayedReaderAfterPong
    module ConnectionMethods
      def call
        if @pong_fiber && !@pong_fiber.equal?(Fiber.current)
          @pong_fiber = nil
          Fiber.blocking { sleep(0.5) }
        end

        super
      end

      private

      def pong
        @pong_fiber = Fiber.current

        super
      end
    end
  end

  class SlowAfterFirstServer < TestServer
    class FastApp < WEBrick::HTTPServlet::AbstractServlet
      def do_GET(_req, res) # rubocop:disable Naming/MethodName
        res.status = 200
        res["Connection"] = "Keep-Alive"
        res.body = "fast"
      end
    end

    class SlowApp < WEBrick::HTTPServlet::AbstractServlet
      def do_GET(_req, res) # rubocop:disable Naming/MethodName
        sleep(0.1)
        res.status = 200
        res["Connection"] = "Keep-Alive"
        res.body = "slow"
      end
    end

    def initialize(options = {})
      super
      mount("/", FastApp)
      mount("/slow", SlowApp)
    end
  end

  # fiber A and B requests are pipelined in the a1, b1, a2, b2 order.
  def test_persistent_http1_fibers_sharing_connection_lost_wakeup
    delayed_fiber = nil

    # forces interleaving of requests from different fibers in the connection queue, and the fiber owning the
    # next request in the queue to read from the socket only after the peer responded to all requests.
    delayed_reader_after_dispatch = Module.new do
      const_set(:InstanceMethods, Module.new do
        private

        def send_request(*)
          super

          sleep(0)
        end
      end)

      const_set(:HTTP1Methods, Module.new do
        define_method(:dispatch) do |request|
          if (next_request = @requests[1]) && !next_request.current_context?
            delayed_fiber ||= next_request.context
          end

          super(request)
        end
      end)

      const_set(:ConnectionMethods, Module.new do
        define_method(:call) do
          if delayed_fiber && delayed_fiber.equal?(Fiber.current)
            delayed_fiber = nil
            Fiber.blocking { sleep(1) }
          end

          super()
        end
      end)
    end

    start_test_servlet(SlowAfterFirstServer) do |server|
      uri = "#{server.origin}/"
      slow_uri = "#{server.origin}/slow"
      http = HTTPX.plugin(SessionWithPool)
                  .plugin(:persistent)
                  .plugin(delayed_reader_after_dispatch)
                  .with(timeout: { request_timeout: 3 })
      results = []
      elapsed = nil

      th = Thread.start do
        Thread.current.abort_on_exception = true

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Fiber.set_scheduler(TestFiberScheduler.new)
        [
          [uri, slow_uri],
          [slow_uri, slow_uri],
        ].each do |uris|
          Fiber.schedule do
            results.concat(http.get(*uris).map(&:status))
          rescue StandardError => e
            results << e
          end
        end
        Fiber.set_scheduler(nil)
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end

      unless th.join(10)
        th.kill
        flunk "fibers sharing the connection did not complete"
      end

      assert results == [200, 200, 200, 200]
      assert elapsed < 2
      assert http.connections.size == 1
    ensure
      http&.close
    end
  end

  def test_persistent_http2_fibers_sharing_connection_after_keep_alive_timeout_lost_wakeup
    start_test_servlet(TestHTTP2Server) do |server|
      uri = "#{server.origin}/"
      http = HTTPX.plugin(SessionWithPool)
                  .plugin(:persistent)
                  .plugin(DelayedReaderAfterPong)
                  .with(
                    ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE },
                    timeout: { keep_alive_timeout: 1, request_timeout: 3 }
                  )
      results = []
      elapsed = nil

      th = Thread.start do
        Thread.current.abort_on_exception = true

        Fiber.set_scheduler(TestFiberScheduler.new)
        Fiber.schedule { verify_status(http.get(uri), 200) }
        Fiber.set_scheduler(nil)

        sleep 1.5 # exhaust keep alive timeout, for PING

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Fiber.set_scheduler(TestFiberScheduler.new)
        2.times do
          Fiber.schedule do
            results << http.get(uri).status
          rescue StandardError => e
            results << e
          end
        end
        Fiber.set_scheduler(nil)
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      end

      unless th.join(10)
        th.kill
        flunk "fibers sharing the connection did not complete"
      end

      assert results == [200, 200]
      assert elapsed < 2
    ensure
      http&.close
    end
  end
end
