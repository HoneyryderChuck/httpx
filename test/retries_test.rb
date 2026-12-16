# frozen_string_literal: true

require_relative "test_helper"

class RetriesTest < Minitest::Test
  include HTTPX

  %i[idle headers body].each do |state|
    define_method :"test_retries_change_request_#{state}_state_not_fully_written" do
      request = request_in_state("POST", state)

      assert retryable?(request)
    end
  end

  def test_retries_request_fully_written
    # non-idempotent
    request = request_in_state("POST", :done)
    assert !retryable?(request)
    # non-idempotent, opt-in
    request = request_in_state("POST", :done, retry_change_requests: true)
    assert retryable?(request)
    # idempotent
    request = request_in_state("PUT", :done)
    assert retryable?(request), "fully written PUT should be retryable"
  end

  def test_retries_request_with_unreplayable_body
    # not started writing
    request = request_in_state("POST", :idle, body: stream_body)
    assert retryable?(request), "unsent POST should be retryable"

    # it doesn't matter what type of request it is
    [
      ["POST", :headers, {}],
      ["POST", :done, { retry_change_requests: true }],
      ["PUT", :headers, {}],
    ].each do |verb, state, options|
      request = request_in_state(verb, state, body: stream_body, **options)

      assert !retryable?(request)
    end
  end

  def test_retries_request_with_rewindable_body
    # a body which can't be copied, but can be read again from the start (ex: faraday multipart).
    request = request_in_state("PUT", :done, body: reader_body(rewindable: true))
    assert request.body.rewindable?
    assert !request.body.replayable?
    assert retryable?(request), "PUT with a rewindable body should be retryable"

    request = request_in_state("PUT", :done, body: reader_body(rewindable: false))
    assert !request.body.rewindable?
    assert !retryable?(request), "PUT with a body which can't be read again should not be retryable"
  end

  def test_retries_request_not_fully_sent
    # request not started.
    [nil, stream_body].each do |body|
      assert not_fully_sent?(request_in_state("POST", :idle, body: body))
    end

    # a fixed-size body can't be handled before it's fully written.
    %i[idle headers body].each do |state|
      assert not_fully_sent?(request_in_state("POST", state, body: "data"))
    end
    assert !not_fully_sent?(request_in_state("POST", :done, body: "data"))

    # a streamed one may be handled as it arrives.
    %i[headers body].each do |state|
      assert !not_fully_sent?(request_in_state("POST", state, body: stream_body))
    end
  end

  def test_retries_auth_error
    # a 401 says the request was not handled, even when fully written.
    %i[headers done].each do |state|
      request = request_in_state("POST", state, session: retries_auth_session)
      assert retries_auth_session.request_not_fully_sent?(request, unauthorized(request), request.options)
    end

    # unless its streamed body started being written, as it can't be sent again whole.
    request = request_in_state("POST", :idle, body: stream_body, session: retries_auth_session)
    assert retries_auth_session.request_not_fully_sent?(request, unauthorized(request), request.options)

    %i[headers body done].each do |state|
      request = request_in_state("POST", state, body: stream_body, session: retries_auth_session)
      assert !retries_auth_session.request_not_fully_sent?(request, unauthorized(request), request.options)
      assert !retries_auth_session.retryable_request?(request, unauthorized(request), request.options)
    end
  end

  private

  def not_fully_sent?(request)
    response = ErrorResponse.new(request, ConnectionError.new("closed"))

    retries_session.request_not_fully_sent?(request, response, request.options)
  end

  def retries_session
    @retries_session ||= HTTPX.plugin(:retries).tap do |session|
      session.singleton_class.__send__(:public, :retryable_request?, :request_not_fully_sent?)
    end
  end

  def retries_auth_session
    @retries_auth_session ||= retries_session.plugin(:auth).authorization { "TOKEN" }.tap do |session|
      session.singleton_class.__send__(:public, :retryable_request?, :request_not_fully_sent?)
    end
  end

  def unauthorized(request)
    request.options.response_class.new(request, 401, "1.1", {})
  end

  def retryable?(request)
    response = ErrorResponse.new(request, ConnectionError.new("closed"))

    retries_session.retryable_request?(request, response, request.options)
  end

  def request_in_state(verb, state, body: "data", session: retries_session, **options)
    request = session.build_request(verb, "http://example.com/", { body: body, **options })
    request.transition(:headers) unless state == :idle
    request.instance_variable_set(:@state, state)
    request
  end

  def reader_body(rewindable:)
    io = StringIO.new("data")
    body = Object.new
    body.define_singleton_method(:read) { |*args| io.read(*args) }
    body.define_singleton_method(:bytesize) { io.size }
    body.define_singleton_method(:rewind) { io.rewind } if rewindable
    body
  end

  def stream_body
    %w[a b].each
  end
end
