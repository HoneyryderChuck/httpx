# frozen_string_literal: true

require_relative "test_helper"

# requests left unfinished, due to an exception or a non-local exit while their response is being received,
# must not leave the connection they're inflight on to be reused by subsequent requests.
class AbandonedRequestTest < Minitest::Test
  include HTTPHelpers

  # HTTP/1.1 keep-alive server; the "/slow" response body is sent in two parts, the second one after +delay+
  # seconds, while any other path responds with the number of the connection it was received on.
  class SlowBodyServer
    attr_reader :connections

    def initialize(delay: 0.5)
      @delay = delay
      @connections = 0
      @server = TCPServer.new("127.0.0.1", 0)
      @threads = []
    end

    def origin
      "http://127.0.0.1:#{@server.addr[1]}"
    end

    def start
      loop do
        sock = @server.accept
        @connections += 1
        conn_number = @connections
        @threads << Thread.new { serve(sock, conn_number) }
      end
    rescue IOError, SystemCallError
      nil
    end

    def shutdown
      @server.close
      @threads.each(&:kill)
    end

    private

    def serve(sock, conn_number)
      loop do
        request = sock.readpartial(4096)
        if request.start_with?("GET /slow")
          sock.write "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n01234"
          sleep(@delay)
          sock.write "56789"
        elsif request.start_with?("GET /redirect")
          sock.write "HTTP/1.1 302 Found\r\nLocation: /slow\r\nContent-Length: 0\r\n\r\n"
        else
          body = "conn#{conn_number}"
          sock.write "HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
        end
      end
    rescue IOError, SystemCallError
      nil
    ensure
      sock.close
    end
  end

  def test_persistent_break_from_stream
    start_test_servlet(SlowBodyServer) do |server|
      session = HTTPX.plugin(:persistent).plugin(:stream).with(timeout: { request_timeout: 3 })

      stream = session.get("#{server.origin}/slow", stream: true)
      stream.each { break } # rubocop:disable Lint/UnreachableLoop

      verify_error_response(stream.request.response, HTTPX::RequestAbortedError)
      assert stream.request.response.error.cause.nil?

      verify_fresh_connection(session, server)
    ensure
      session&.close
    end
  end

  def test_persistent_exception_from_stream
    start_test_servlet(SlowBodyServer) do |server|
      session = HTTPX.plugin(:persistent).plugin(:stream).with(timeout: { request_timeout: 3 })

      stream = session.get("#{server.origin}/slow", stream: true)
      assert_raises(ArgumentError) do
        stream.each { raise ArgumentError } # rubocop:disable Lint/UnreachableLoop
      end

      verify_error_response(stream.request.response, HTTPX::RequestAbortedError)
      assert stream.request.response.error.cause.is_a?(ArgumentError)

      verify_fresh_connection(session, server)
    ensure
      session&.close
    end
  end

  def test_wrapped_break_from_stream
    start_test_servlet(SlowBodyServer) do |server|
      HTTPX.plugin(:stream).with(timeout: { request_timeout: 3 }).wrap do |session|
        session.get("#{server.origin}/slow", stream: true).each { break } # rubocop:disable Lint/UnreachableLoop

        verify_fresh_connection(session, server)
      end
    end
  end

  def test_break_from_stream
    start_test_servlet(SlowBodyServer) do |server|
      session = HTTPX.plugin(:stream).with(timeout: { request_timeout: 3 })

      session.get("#{server.origin}/slow", stream: true).each { break } # rubocop:disable Lint/UnreachableLoop

      verify_fresh_connection(session, server)
    end
  end

  def test_persistent_break_from_redirected_stream
    start_test_servlet(SlowBodyServer) do |server|
      session = HTTPX.plugin(:persistent).plugin(:follow_redirects).plugin(:stream).with(timeout: { request_timeout: 3 })

      session.get("#{server.origin}/redirect", stream: true).each { break } # rubocop:disable Lint/UnreachableLoop

      verify_fresh_connection(session, server)
    ensure
      session&.close
    end
  end

  private

  # the next request must be served on a new connection (instead of reading the rest of the abandoned response).
  def verify_fresh_connection(session, server)
    sleep 0.6 # rest of the abandoned response lands on the socket meanwhile

    response = session.get("#{server.origin}/fast")
    verify_status(response, 200)
    assert response.to_s == "conn#{server.connections}",
           "expected a response from a new connection, got #{response.to_s.inspect} (connections: #{server.connections})"
    assert server.connections == 2
  end
end
