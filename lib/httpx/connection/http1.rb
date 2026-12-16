# frozen_string_literal: true

require "httpx/parser/http1"

module HTTPX
  class Connection::HTTP1
    include Callbacks
    include Loggable

    MAX_REQUESTS = 200
    CRLF = "\r\n"

    UPCASED = {
      "www-authenticate" => "WWW-Authenticate",
      "http2-settings" => "HTTP2-Settings",
      "content-md5" => "Content-MD5",
      "last-event-id" => "Last-Event-ID",
    }.freeze
    attr_reader :pending, :requests

    attr_accessor :max_concurrent_requests

    def initialize(buffer, pending, options)
      @options = options
      @max_concurrent_requests = @options.max_concurrent_requests || MAX_REQUESTS
      @max_requests = @options.max_requests
      @parser = Parser::HTTP1.new(self, options.max_response_headers, options.max_response_header_value_size)
      @buffer = buffer
      @version = [1, 1]
      @pending = pending
      @requests = []
      @callbacks = @request = nil
      @handshake_completed = @pipelining = false
    end

    def timeout
      @options.timeout.operation_timeout
    end

    def interests
      request = @request || @requests.first

      return unless request

      return :w if request.interests == :w || !@buffer.empty?

      :r
    end

    def reset
      @max_requests = @options.max_requests || MAX_REQUESTS
      @parser.reset!
      @handshake_completed = false
    end

    # move incompleted requests back to pending queue.
    def reset_requests
      completed_idx = 0
      @requests.each_with_index do |request, idx|
        if (response = request.response)
          if !@pipelining || response.finished?
            completed_idx = idx + 1
            next
          end
          response.body.close
        end

        request.transition(:idle)
      end
      # drop completed requests
      @requests.shift(completed_idx)
      @pending.unshift(*@requests)
      @requests.clear
    end

    def close
      reset
      reset_requests
      emit(:close)
    end

    def exhausted?
      !@max_requests.positive?
    end

    def empty?
      # this means that for every request there's an available
      # partial response, so there are no in-flight requests waiting.
      @requests.empty? || (
        # checking all responses can be time-consuming. Alas, as in HTTP/1, responses
        # do not come out of order, we can get away with checking first and last.
        !@requests.first.response.nil? &&
        (@requests.size == 1 || !@requests.last.response.nil?)
      )
    end

    def <<(data)
      @parser << data
    end

    def send(request, head = false) # rubocop:disable Naming/PredicateMethod
      unless can_buffer_pending_requests?
        head ? @pending.unshift(request) : @pending << request
        return false
      end

      @requests << request
      emit(:request_accepted, request)
      true
    end

    def consume
      concurrent_requests_limit = [@max_concurrent_requests, @max_requests].min
      first_request = @requests.first
      @requests.each_with_index do |request, idx|
        break if idx >= concurrent_requests_limit

        case request.state
        when :done
          # already sent
          next
        when :idle
          # Only consecutive idempotent requests can share a pipeline.
          break if idx.positive? && (!first_request.idempotent? || !request.idempotent?)

          # signal an active pipeline
          @pipelining = idx.positive?
        end

        handle(request) if request.can_buffer?

        # only move on to the next one if current request fully buffered
        break unless request.state == :done
      end
    end

    # HTTP Parser callbacks
    #
    # must be public methods, or else they won't be reachable

    def on_start
      log(level: 2) { "parsing begins" }
    end

    def on_headers(h)
      request = @request = @requests.first

      return if request.response

      request.log(level: 2) { "headers received" }
      headers = request.options.headers_class.new(h)
      response = request.options.response_class.new(request,
                                                    @parser.status_code,
                                                    @parser.http_version,
                                                    headers)
      request.log(color: :yellow) { "-> HEADLINE: #{response.status} HTTP/#{@parser.http_version}" }
      request.log(color: :yellow) { response.headers.each.map { |f, v| "-> HEADER: #{f}: #{log_redact_headers(v)}" }.join("\n") }

      if response.content_length && response.content_length > request.options.max_response_body_size
        raise HTTPX::Error, "maximum response body size exceeded"
      end

      request.response = response
      on_complete if response.finished?
    end

    def on_trailers(h)
      request = @request

      return unless request

      response = request.response

      request.log(level: 2) { "trailer headers received" }
      request.log(color: :yellow) { h.each.map { |f, v| "-> HEADER: #{f}: #{log_redact_headers(v.join(", "))}" }.join("\n") }
      response.merge_headers(h)
    end

    def on_data(chunk)
      request = @request

      return unless request

      request.log(color: :green) { "-> DATA: #{chunk.bytesize} bytes..." }
      request.log(level: 2, color: :green) { "-> #{log_redact_body(chunk.inspect)}" }

      response = request.response

      response << chunk
    end

    def dispatch(request)
      @requests.shift
      emit(:response, request, request.response)
    end

    def on_complete
      request = @request

      return unless request

      request.log(level: 2) { "parsing complete" }

      if request.expects?
        @parser.reset!
        return handle(request)
      end

      @request = nil
      response = request.response #: Response
      dispatch(request)

      if @parser.upgrade?
        response << @parser.upgrade_data
        @parser.reset!
        throw(:called)
      end

      @parser.reset!
      @max_requests -= 1
      manage_connection(request, response)

      if exhausted?
        reset_requests

        emit(:exhausted)
      elsif @requests.any?
        consume
      else
        send(@pending.shift, true) unless @pending.empty?
      end
    end

    def handle_error(ex, request = nil)
      if (ex.is_a?(EOFError) || ex.is_a?(TimeoutError)) && @request &&
         (response = @request.response) && response.is_a?(Response) &&
         !response.headers.key?("content-length") &&
         !response.headers.key?("transfer-encoding")
        # if the response does not contain a content-length header, the server closing the
        # connnection is the indicator of response consumed.
        # https://greenbytes.de/tech/webdav/rfc2616.html#rfc.section.4.4
        dispatch(@request)
        catch(:called) { disable }
        return
      end

      if @pipelining
        catch(:called) { disable }
      else
        fail_one_on_disconnected = fails_one?(ex)

        while (req = @requests.shift)
          next if request && request == req

          emit(:error, req, ex)

          next unless fail_one_on_disconnected

          # only fails the first request, allow the remainder of requests to open their own
          # socket.
          catch(:called) { disable }
          return
        end
        while (req = @pending.shift)
          next if request && request == req

          emit(:error, req, ex)
        end
      end
    end

    def ping
      reset
      emit(:reset)
    end

    def waiting_for_ping?
      false
    end

    def no_more_requests?
      @requests.empty?
    end

    private

    def can_buffer_pending_requests?
      @max_requests.positive? && @max_requests > @requests.size
    end

    def manage_connection(request, response)
      connection = response.headers["connection"]
      case connection
      when /keep-alive/i
        if @handshake_completed
          if @max_requests.zero?
            reset_requests
            emit(:exhausted)
          end
          return
        end

        keep_alive = response.headers["keep-alive"]
        return unless keep_alive

        parameters = Hash[keep_alive.split(/ *, */).map do |pair|
          pair.split(/ *= */, 2)
        end]
        @max_requests = parameters["max"].to_i - 1 if parameters.key?("max")

        emit(:keep_alive_timeout, parameters["timeout"].to_i) if parameters.key?("timeout")
        @handshake_completed = true
      when /close/i
        disable
      when nil
        # In HTTP/1.1, it's keep alive by default
        return if response.version == "1.1" && request.headers["connection"] != "close"

        disable
      end
    end

    def fails_one?(ex)
      ex.is_a?(EOFError) || ex.is_a?(Errno::ECONNRESET)
    end

    def disable
      # server doesn't handle pipelining, and probably doesn't support keep-alive. Fallback to send only
      # 1 keep alive request.
      @max_concurrent_requests = 1
      reset
      emit(:reset)
      throw(:called)
    end

    def set_protocol_headers(request)
      if !request.headers.key?("content-length") &&
         request.body.bytesize == Float::INFINITY
        request.body.chunk!
      end

      extra_headers = {}

      unless request.headers.key?("connection")
        connection_value = if request.persistent?
          # when in a persistent connection, the request can't be at
          # the edge of a renegotiation
          if @requests.index(request) + 1 < @max_requests
            "keep-alive"
          else
            "close"
          end
        else
          # when it's not a persistent connection, it sets "Connection: close" always
          # on the last request of the possible batch (either allowed max requests,
          # or if smaller, the size of the batch itself)
          requests_limit = [@max_requests, @requests.size].min
          if request == @requests[requests_limit - 1]
            "close"
          else
            "keep-alive"
          end
        end

        extra_headers["connection"] = connection_value
      end
      extra_headers["host"] = request.authority unless request.headers.key?("host")
      extra_headers
    end

    def handle(request)
      catch(:buffer_full) do
        request.transition(:headers)
        join_headers(request) if request.state == :headers
        request.transition(:body)
        join_body(request) if request.state == :body
        request.transition(:trailers)
        # HTTP/1.1 trailers should only work for chunked encoding
        join_trailers(request) if request.body.chunked? && request.state == :trailers
        request.transition(:done)
      end
    end

    def join_headline(request)
      "#{request.verb} #{request.path} HTTP/#{@version.join(".")}"
    end

    def join_headers(request)
      headline = join_headline(request)
      @buffer << headline << CRLF
      request.log(color: :yellow) { "<- HEADLINE: #{headline.chomp.inspect}" }
      extra_headers = set_protocol_headers(request)
      join_headers2(request, request.headers.each(extra_headers))
      request.log { "<- " }
      @buffer << CRLF
    end

    def join_body(request)
      return if request.body.empty?

      while (chunk = request.drain_body)
        request.log(color: :green) { "<- DATA: #{chunk.bytesize} bytes..." }
        request.log(level: 2, color: :green) { "<- #{log_redact_body(chunk.inspect)}" }
        @buffer << chunk
        throw(:buffer_full, request) if @buffer.full?
      end

      return unless (error = request.drain_error)

      raise error
    end

    def join_trailers(request)
      if request.trailers? && request.callbacks_for?(:trailers)
        join_headers2(request, request.trailers)
        request.log { "<- " }
      end

      @buffer << CRLF
    end

    def join_headers2(request, headers)
      headers.each do |field, value|
        field = capitalized(field)
        request.log(color: :yellow) { "<- HEADER: #{[field, log_redact_headers(value)].join(": ")}" }
        @buffer << "#{field}: #{value}#{CRLF}"
      end
    end

    def capitalized(field)
      UPCASED.fetch(field) { field.split("-").map(&:capitalize).join("-") }
    end
  end
end
