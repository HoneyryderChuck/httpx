# frozen_string_literal: true

require_relative "../test_helper"

class HTTP1ConnectionTest < Minitest::Test
  include HTTPX

  def test_reset_requests_drops_request_with_partial_response
    a = sent_request("/a", response: true)

    pending = reset_requests(a)

    assert pending.empty?, "request with a response should not be resent (pending: #{paths(pending)})"
  end

  def test_reset_requests_keeps_inflight_requests_without_response
    a = sent_request("/a")
    b = request("/b")

    pending = reset_requests(a, b)

    assert paths(pending) == %w[/a /b], "expected /a and /b to be resent (pending: #{paths(pending)})"
    assert a.state == :idle
  end

  def test_reset_requests_drops_only_requests_with_response
    a = sent_request("/a", response: true)
    b = sent_request("/b")
    c = request("/c")

    pending = reset_requests(a, b, c)

    assert paths(pending) == %w[/b /c], "expected /b and /c to be resent (pending: #{paths(pending)})"
    assert b.state == :idle
  end

  def test_reset_requests_puts_requests_ahead_of_pending_queue
    a = sent_request("/a")
    queued = request("/queued")

    pending = reset_requests(a, pending: [queued])

    assert paths(pending) == %w[/a /queued], "expected /a ahead of /queued (pending: #{paths(pending)})"
  end

  def test_pipeline_waits_for_the_entire_request_body
    buffer = Buffer.new(128)
    parser = Connection::HTTP1.new(buffer, [], options)
    upload = Request.new("PUT", "http://example.com/a", options, body: ["a" * 128, "tail"])
    parser.send(upload)
    parser.send(request("/b"))
    parser.consume

    assert upload.state == :body
    assert !buffer.to_s.include?("GET /b")
    buffer.clear
    parser.consume
    assert buffer.to_s.start_with?("tailGET /b")
  end

  def test_keep_alive_limit_allows_the_next_pending_request
    parser = Connection::HTTP1.new(Buffer.new(16_384), [], Options.new(max_requests: 1))
    assert parser.send(request("/a"))
    assert !parser.send(request("/b"))
    parser.consume
    parser << "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nKeep-Alive: max=2\r\nContent-Length: 0\r\n\r\n"

    assert paths(parser.requests) == %w[/b]
    assert parser.pending.empty?
  end

  def test_persistent_pipeline_only_closes_at_the_socket_limit
    buffer = Buffer.new(16_384)
    parser = Connection::HTTP1.new(buffer, [], Options.new(max_requests: 3))
    a, b, c = %w[/a /b /c].map { |path| request(path) }
    [a, b, c].each { |req| req.persistent = true }
    parser.send(a)
    parser.consume
    assert buffer.to_s.include?("Connection: keep-alive")

    buffer.clear
    parser.send(b)
    parser.send(c)
    parser.consume
    assert buffer.to_s.scan(/^Connection: (\S+)/).flatten == %w[keep-alive close]
  end

  private

  def reset_requests(*requests, pending: [])
    parser = Connection::HTTP1.new(Buffer.new(16_384), pending, options)
    requests.each { |req| assert parser.send(req) }
    parser.reset_requests
    assert parser.requests.empty?
    pending
  end

  def request(path)
    Request.new("GET", "http://example.com#{path}", options)
  end

  def sent_request(path, response: false)
    req = request(path)
    req.transition(:headers)
    req.transition(:body)
    req.transition(:done)
    req.response = Response.new(req, 200, "1.1", {}) if response
    req
  end

  def paths(requests)
    requests.map(&:path)
  end

  def options
    @options ||= Options.new
  end
end
