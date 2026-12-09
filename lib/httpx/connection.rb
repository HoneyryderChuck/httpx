# frozen_string_literal: true

require "resolv"
require "forwardable"
require "httpx/io"
require "httpx/buffer"

module HTTPX
  # The Connection can be watched for IO events.
  #
  # It contains the +io+ object to read/write from, and knows what to do when it can.
  #
  # It defers connecting until absolutely necessary. Connection should be triggered from
  # the IO selector (until then, any request will be queued).
  #
  # A connection boots up its parser after connection is established. All pending requests
  # will be redirected there after connection.
  #
  # A connection can be prevented from closing by the parser, that is, if there are pending
  # requests. This will signal that the connection was prematurely closed, due to a possible
  # number of conditions:
  #
  # * Remote peer closed the connection ("Connection: close");
  # * Remote peer doesn't support pipelining;
  #
  # A connection may also route requests for a different host for which the +io+ was connected
  # to, provided that the IP is the same and the port and scheme as well. This will allow to
  # share the same socket to send HTTP/2 requests to different hosts.
  #
  class Connection
    extend Forwardable
    include Loggable
    include Callbacks

    using URIExtensions

    def_delegator :@write_buffer, :empty?

    attr_reader :type, :io, :origin, :origins, :state, :pending, :options, :ssl_session, :sibling,
                :read_buffer, :write_buffer

    attr_accessor :current_selector, :current_session, :family

    protected :ssl_session, :sibling, :read_buffer, :write_buffer

    def initialize(uri, options)
      @current_session = @current_selector = @max_concurrent_requests =
                           @parser = @sibling = @coalesced_connection = @altsvc_connection =
                                                  @callbacks = @ping_timer = @family =
                                                                 @io = @ssl_session = @timeout = @connected_at = @response_received_at = nil

      @exhausted = @cloned = @main_sibling =
                     @reset_timeout_on_call =
                       # variable used to gate against a potential endless loop where the peer continuously closes the connection with
                       # GOAWAY frames without ever processing a request.
                       @previously_exhausted_with_error = false

      @options = Options.new(options)
      @type = initialize_type(uri, @options)
      @origins = [uri.origin]
      @origin = Utils.to_uri(uri.origin)
      @window_size = @options.window_size
      @read_buffer = Buffer.new(@options.buffer_size)
      @write_buffer = Buffer.new(@options.buffer_size)
      @pending = []
      @keep_alive_timeout = @options.timeout.keep_alive_timeout
      @no_more_requests_counter = 0

      if @options.io
        # if there's an already open IO, get its
        # peer address, and force-initiate the parser
        transition(:already_open)
        @io = build_socket
        parser
      else
        transition(:idle)
      end

      case (addresses = @options.addresses)
      when Array
        self.addresses = addresses
      when Hash
        # TODO: && @origin.host not an IP
        self.addresses = addresses[@origin.host]
      end
    end

    # dupped initialization
    def initialize_dup(orig)
      super
      @callbacks = @parser = @sibling = @coalesced_connection = @altsvc_connection = @ping_timer = nil
      @exhausted = @previously_exhausted_with_error = false
      @no_more_requests_counter = 0
      @origins = orig.origins.dup
      @read_buffer = Buffer.new(@options.buffer_size)
      @write_buffer = Buffer.new(@options.buffer_size)
      @pending = []
      transition(:idle)

      if @io
        # initialize new IO object with the same set of addresses
        addresses = @io.addresses
        @io = nil
        self.addresses = addresses
      end

      return unless @current_session && @current_selector

      @current_session.pin(self, @current_selector)
    end

    def peer
      @origin
    end

    # this is a semi-private method, to be used by the resolver
    # to initiate the io object.
    def addresses=(addrs)
      if @io
        @io.add_addresses(addrs)
      else
        @io = build_socket(addrs)
      end
    end

    def addresses
      @io && @io.addresses
    end

    def addresses?
      @io && @io.addresses?
    end

    def match?(uri, options)
      return false if @state == :closing || (!used? && @state == :closed)

      match_origin?(uri) && @options.connection_options_match?(options)
    end

    def mergeable?(connection)
      return false if @state == :closing || @state == :closed || !@io

      # do not coalesce with HEv2 sibling
      return false if @sibling.equal?(connection)

      return false unless connection.addresses

      (
        (open? && @origin == connection.origin) ||
        !(@io.addresses & (connection.addresses || [])).empty?
      ) && @options.connection_options_match?(connection.options)
    end

    # coalesces +self+ into +connection+.
    def coalesce!(connection)
      @coalesced_connection = connection

      close_sibling
      connection.merge(self)
    end

    def coalesced?
      @coalesced_connection
    end

    # coalescable connections need to be mergeable!
    # but internally, #mergeable? is called before #coalescable?
    def coalescable?(connection)
      if @io.protocol == "h2" &&
         @origin.scheme == "https" &&
         connection.origin.scheme == "https" &&
         @io.can_verify_peer?
        @io.verify_hostname(connection.origin.host)
      else
        @origin == connection.origin
      end
    end

    def merge(connection)
      @origins |= connection.instance_variable_get(:@origins)
      if @ssl_session.nil? && (ssl_session = connection.ssl_session)
        @ssl_session = ssl_session
        # the socket only needs the merged session if it can still resume it,
        # i.e. if TLS hasn't been negotiated yet.
        @io.ssl_session = ssl_session if @io.is_a?(SSL) && !@io.connected?
      end
      connection.purge_pending do |req|
        req.transition(:idle)
        send(req)
      end
    end

    # returns the number of pending requests both in the connection as well as parser
    # pending queues
    def pending_count
      @pending.size
    end

    def purge_pending(&block)
      pending = @pending.dup
      @pending.clear
      pending.each(&block)
    end

    def io_connected?
      return @coalesced_connection.io_connected? if @coalesced_connection

      @io && (@io.state == :connected || @io.connected?)
    end

    def connecting?(state = @state)
      state == :idle
    end

    # whether the connection can be removed from the selector.
    def closed_for_select?
      @state == :closed
    end

    # used in error messages when the selector loop gets corrupted.
    def diagnostics
      parser = @parser
      protocol =
        case parser
        when HTTP1 then "h1"
        when HTTP2 then "h2"
        end
      state = +"parser:#{protocol}"
      if parser
        state << ",parser-interests:#{parser.interests.inspect},parser-empty?:#{parser.empty?}," \
                 "parser-pending:#{parser.pending.size}"
        state << ",parser-requests:#{parser.requests.size}" if parser.respond_to?(:requests)
        state << ",parser-streams:#{parser.streams.size}" if parser.respond_to?(:streams)
      end
      state << ",write-buffer:#{@write_buffer.bytesize},exhausted:#{@exhausted}," \
               "connected-at:#{@connected_at.inspect},timeout:#{@timeout.inspect}," \
               "current-selector:#{@current_selector&.object_id.inspect}," \
               "sibling:#{@sibling&.object_id.inspect},coalesced:#{@coalesced_connection&.object_id.inspect}"
      state
    end

    def inflight?
      @parser && (
        # parser may be dealing with other requests (possibly started from a different fiber)
        !@parser.empty? ||
        # connection may be doing connection termination handshake
        !@write_buffer.empty?
      )
    end

    def interests
      # connecting
      if connecting?
        try_connect

        return @io.interests if connecting?
      end

      @parser&.interests
    rescue Error => e
      on_error(e)
      nil
    end

    def to_io
      @io.to_io
    end

    def call
      if @reset_timeout_on_call
        @timeout = nil
        @reset_timeout_on_call = false
      end

      case @state
      when :idle
        return if no_more_requests?

        try_connect

        # when opening the tcp or ssl socket fails
        return if @state == :closed

        consume
      when :closed
        return if no_requests_to_handle?

        # there are pending requests to send, restart the state machine.
        idling

        # @fiber-switch-guard
        # fiber may have switch after ensuring that @io is closed.
        return unless @state == :idle

        call
      when :closing
        # if bytes are available, that's the client GOAWAY frame. Otherwise, the peer closed it.
        sending_goaway = !@write_buffer.empty?

        consume

        if sending_goaway
          # parser may have inflight streams which need terminating.
          @parser&.close
          transition(:closed)
        elsif @state == :closing
          return
        end

        # @fiber-switch-guard
        # fiber may have switch while closing @io.
        return if @state == :closed &&
                  # only remain here if there are pending requests.
                  @pending.empty?

        call
      when :open
        consume
      end
      nil
    rescue Errno::ECONNRESET,
           Errno::EINVAL,
           SocketError,
           IOError,
           TLSError => e
      @write_buffer.clear
      on_io_error(e)
    rescue Error => e
      @write_buffer.clear
      on_error(e)
    rescue Exception => e # rubocop:disable Lint/RescueException
      force_close(true)
      raise e
    end

    def initial_call
      call
    end

    def close
      transition(:active) if @state == :inactive

      @parser&.close
    end

    def terminate
      case @state
      when :idle
        purge_after_closed

        # @fiber-switch-guard
        if @io.can_disconnect? && @pending.empty?
          @state = :closed
          disconnect
          return
        end
      when :closed
        @connected_at = nil
      end

      close
    end

    # bypasses state machine rules while setting the connection in the
    # :closed state.
    def force_close(delete_pending = false)
      force_purge
      return unless @state == :closed

      if delete_pending
        @pending.clear
      elsif (parser = @parser)
        parser.reset_requests if parser.respond_to?(:reset_requests)
        return unless @pending.empty?
      end

      disconnect
      emit(:force_closed, delete_pending)
    end

    # bypasses the state machine to force closing of connections still connecting.
    # **only** used for Happy Eyeballs v2.
    def force_reset(cloned = false)
      @state = :closing
      @cloned = cloned
      transition(:closed)
    end

    def reset
      return if @state == :closed

      # do not reset a connection which may have restarted back to :idle, such when the parser resets
      # (example: HTTP/1 parser disabling pipelining)
      return if @state == :idle && @pending.any?

      reset_ping_timer

      parser = @parser

      if parser && parser.respond_to?(:max_concurrent_requests)
        # @type var parser: HTTP1

        # if connection being reset has at some downgraded the number of concurrent
        # requests, such as in the case where an attempt to use HTTP/1 pipelining failed,
        # keep that information around.
        @max_concurrent_requests = parser.max_concurrent_requests
      end

      transition(:closing)
      transition(:closed)
    end

    def send(request)
      return @coalesced_connection.send(request) if @coalesced_connection

      request.connection = self

      if @parser && !@write_buffer.full?
        if keep_alive_expired?
          # when pushing a request into an existing connection, we have to check whether there
          # is the possibility that the connection might have extended the keep alive timeout.
          # for such cases, we want to ping for availability before deciding to shovel requests.
          log(level: 3) { "keep alive timeout expired, pinging connection..." }
          @pending << request
          transition(:active) if @state == :inactive
          request.ping!
          ping(request)
          return
        end

        send_request_to_parser(request)
      else
        set_connection_timeouts(request) if connecting?

        @pending << request
      end
    end

    def timeout
      return if @state == :closed || @state == :inactive

      timeout = @timeout || @options.timeout.operation_timeout

      return timeout unless connecting? && (attempt_timeout = connect_attempt_time_left)

      # the attempt may already be overdue
      attempt_timeout = 0 unless attempt_timeout.positive?

      timeout && timeout < attempt_timeout ? timeout : attempt_timeout
    end

    def idling
      purge_after_closed

      return unless @state == :closed

      @write_buffer.clear
      transition(:idle)

      @pending.each { |req| req.transition(:idle) }

      return unless @parser

      @parser.reset_requests if @parser.respond_to?(:reset_requests)
      @parser = nil
    end

    def used?
      @connected_at
    end

    def deactivate
      # safety net so that connection state does not corrupt.
      clear_pending_requests

      transition(:inactive)
    end

    def open?
      @state == :open || @state == :inactive
    end

    def handle_socket_timeout(interval)
      error = OperationTimeoutError.new(interval, "timed out while waiting on select")
      error.set_backtrace(caller)
      on_error(error)
    end

    def sibling=(connection)
      @sibling = connection

      return unless connection

      @main_sibling = connection.sibling.nil?

      return unless @main_sibling

      connection.sibling = self
    end

    def handle_connect_error(error)
      return on_error(error) unless @sibling && @sibling.connecting?

      @sibling.merge(self)

      force_reset(true)
    end

    # disconnects from the current session it's attached to
    def disconnect # rubocop:disable Naming/PredicateMethod
      return false if @exhausted # it'll reset

      return false unless (current_session = @current_session) && (current_selector = @current_selector)

      @current_session = @current_selector = nil

      # NOTE: don't change state of the connection after this call!
      # the connection is checked back into the pool, and may be checked out by
      # another thread before the next statement.
      current_session.deselect_connection(self, current_selector, @cloned)
      true
    end

    def on_connect_error(e)
      # connect errors, exit gracefully
      error = ConnectionError.new(e.message)
      error.set_backtrace(e.backtrace)
      handle_connect_error(error) if connecting?
      force_close
    end

    def on_io_error(e)
      on_error(e)

      # do not force close if parser resets the connection.
      # can happen i.e. when HTTP/1.1 pipelining is disabled.
      return if @state == :idle && @pending.any?

      force_close(true)
    end

    def on_error(error, request = nil)
      if error.is_a?(OperationTimeoutError)
        # inactive connections do not contribute to the select loop, therefore
        # they should not fail due to such errors.
        return if @state == :inactive

        attempt_timeout = connect_attempt_time_left if connecting?

        current_timeout = @timeout
        current_timeout ||= @options.timeout.operation_timeout unless @state == :closed

        if current_timeout
          # if @timeout isn't set, it's not a completion-based timeout, i.e.
          # operation timeout; in such a case, we have to reset it once it piggybacks.
          @reset_timeout_on_call ||= @timeout.nil?

          @timeout = current_timeout - error.timeout

          if @timeout.positive?
            # if this was a connect timeout error and there are more addresses to try.
            connect_next(error) if attempt_timeout && !attempt_timeout.positive?
            return
          end

          @timeout = nil
          @reset_timeout_on_call = false
        elsif attempt_timeout
          # when request timeouts are set instead.
          connect_next(error) unless attempt_timeout.positive?
          return
        else
          # the select interval came from another selectable, as this one has no timeout set.
          return
        end

        error = error.to_connection_error if connecting?
      end
      handle_error(error, request)
      reset
    end

    # simplecov:disable
    def inspect
      "#<#{self.class}:#{object_id} " \
        "@origin=#{@origin} " \
        "@state=#{@state} " \
        "@pending=#{@pending.size} " \
        "@io=#{@io}>"
    end
    # simplecov:enable

    private

    # whether the time since the last response exceeds the keep-alive timeout.
    def keep_alive_expired?
      return false unless (response_received_at = @response_received_at) && (keep_alive_timeout = @keep_alive_timeout)

      Utils.elapsed_time(response_received_at) > keep_alive_timeout
    end

    def match_origin?(uri)
      @origins.include?(uri.origin) &&
        # if there is more than one origin to match, it means that this connection
        # was the result of coalescing. To prevent blind trust in the case where the
        # origin came from an ORIGIN frame, we're going to verify the hostname with the
        # SSL certificate
        (@origins.size == 1 || @origin == uri.origin || (@io.is_a?(SSL) && @io.verify_hostname(uri.host)))
    end

    # the time left until the attempt to connect to the current address should be abandoned.
    def connect_attempt_time_left
      io = @io

      return unless io.respond_to?(:connect_attempt_time_left)

      io.connect_attempt_time_left
    end

    def connect_next(error)
      @io.next_address!(error)

      connect
    end

    def try_connect
      emit(:connecting)
      connect
    end

    def connect
      transition(:open)
    end

    def consume
      return unless @io

      catch(:called) do
        epiped = false
        loop do
          # connection may have
          return if @state == :idle

          parser.consume

          # we exit if there's no more requests to process
          #
          # this condition takes into account:
          #
          # * the number of pending requests
          # * the number of inflight requests
          # * whether the write buffer has bytes (i.e. for close handshake)
          if no_more_requests? && @write_buffer.empty?

            # terminate if an altsvc connection has been established
            terminate if @altsvc_connection

            return
          end

          @timeout = @current_timeout

          read_drained = false
          write_drained = nil

          #
          # tight read loop.
          #
          # read as much of the socket as possible.
          #
          # this tight loop reads all the data it can from the socket and pipes it to
          # its parser.
          #
          loop do
            siz = @io.read(@window_size, @read_buffer)
            log(level: 3, color: :cyan) { "IO READ: #{siz} bytes... (wsize: #{@window_size}, rbuffer: #{@read_buffer.bytesize})" }
            unless siz
              @write_buffer.clear

              ex = EOFError.new("descriptor closed")
              ex.set_backtrace(caller)
              on_error(ex)
              return
            end

            # socket has been drained. mark and exit the read loop.
            if siz.zero?
              read_drained = @read_buffer.empty?
              epiped = false
              break
            end

            parser << @read_buffer.to_s

            # continue reading if possible.
            break if (interests == :w && !epiped) ||
                     # exit the read loop if connection is closed
                     @state == :closed

            # exit #consume altogether if all outstanding requests have been dealt with
            if no_more_requests? && @write_buffer.empty? # rubocop:disable Style/Next

              # terminate if an altsvc connection has been established
              terminate if @altsvc_connection

              return
            end
          end unless ((ints = interests).nil? || ints == :w) && !epiped

          #
          # tight write loop.
          #
          # flush as many bytes as the sockets allow.
          #
          loop do
            # buffer has been drained, mark and exit the write loop.
            if @write_buffer.empty?
              # we only mark as drained on the first loop
              write_drained = write_drained.nil? && !@parser&.no_more_requests?

              break
            end

            begin
              siz = @io.write(@write_buffer)
            rescue Errno::EPIPE
              # this can happen if we still have bytes in the buffer to send to the server, but
              # the server wants to respond immediately with some message, or an error. An example is
              # when one's uploading a big file to an unintended endpoint, and the server stops the
              # consumption, and responds immediately with an authorization of even method not allowed error.
              # at this point, we have to let the connection switch to read-mode.
              log(level: 2) { "pipe broken, could not flush buffer..." }
              epiped = true
              read_drained = false
              break
            end
            log(level: 3, color: :cyan) { "IO WRITE: #{siz} bytes..." }
            unless siz
              @write_buffer.clear

              ex = EOFError.new("descriptor closed")
              ex.set_backtrace(caller)
              on_error(ex)
              return
            end

            # socket closed for writing. mark and exit the write loop.
            if siz.zero?
              write_drained = !@write_buffer.empty?
              break
            end

            # exit write loop if marked to consume from peer, or is closing.
            break if (ints = interests) == :r || @state == :closed

            write_drained = false
          end unless (ints = interests) == :r

          # fill the write buffer with more requests
          send_pending if @state == :open

          # return if socket is drained
          next unless (ints != :r || read_drained) && (ints != :w || write_drained)

          # gotta go back to the event loop. It happens when:
          #
          # * the socket is drained of bytes or it's not the interest of the conn to read;
          # * theres nothing more to write, or it's not in the interest of the conn to write;
          log(level: 3) { "(#{ints}): WAITING FOR EVENTS..." }
          return
        end
      end
    end

    def send_pending
      while (request = @pending.shift)
        # request may have been rerouted to the pending list
        break unless send_request_to_parser(request, true)
      end
    end

    def parser
      @parser ||= build_parser
    end

    def send_request_to_parser(request, head = false)
      request.peer_address = @io&.ip&.address

      if @state == :inactive
        transition(:active)
        # mark request as ping, as this inactive connection may have been
        # closed by the server, and we don't want that to influence retry
        # bookkeeping.
        request.ping!
      end

      parser.send(request, head)
    end

    def build_parser(protocol = @io.protocol)
      parser = parser_type(protocol).new(@write_buffer, @pending, @options)
      set_parser_callbacks(parser)
      parser.max_concurrent_requests = @max_concurrent_requests if @max_concurrent_requests && parser.respond_to?(:max_concurrent_requests=)
      parser
    end

    def set_parser_callbacks(parser)
      parser.on(:request_accepted, &method(:set_request_timeouts))
      parser.on(:response) do |request, response|
        AltSvc.emit(request, response) do |alt_origin, origin, alt_params|
          build_altsvc_connection(alt_origin, origin, alt_params)
        end
        @previously_exhausted_with_error = false
        @response_received_at = Utils.now
        @no_more_requests_counter = 0
        response.finish!
        request.emit_response(response)
      end
      parser.on(:altsvc) do |alt_origin, origin, alt_params|
        build_altsvc_connection(alt_origin, origin, alt_params)
      end

      parser.on(:pong, &method(:pong))

      parser.on(:promise) do |request, stream|
        request.emit(:promise, parser, stream)
      end
      parser.on(:exhausted) do |error|
        parser.reset_requests

        if error
          if @previously_exhausted_with_error
            @previously_exhausted_with_error = false
            on_error(error)
            next
          else
            # in case the error came while waiting for a PING ack.
            reset_ping_timer

            @previously_exhausted_with_error = true
          end
        end

        @exhausted = true
        parser.close

        # @fiber-switch-guard
        # fiber may have switched while closing @io, check whether still in the exhausted loop.
        next unless @exhausted

        idling

        @exhausted = false
      end
      parser.on(:origin) do |origin|
        @origins |= [origin]
      end
      parser.on(:closing) do
        # this happens if the peer server sent a GOAWAY frame while there are inflight
        # streams; moving to :closing ensures that new requests won't be sent to this
        # connection, while keeping it around to complete unfinished work
        reset_ping_timer
        transition(:closing)
      end
      parser.on(:close) do
        reset
      end
      parser.on(:close_handshake) do
        consume unless @state == :closed
      end
      parser.on(:reset) do
        parser.reset_requests

        reset

        next unless @state == :closed

        # @fiber-switch-guard
        # :reset event only fired in http/1.1, so this guarantees
        # that the connection will be closed here.
        call unless no_more_requests?
      end
      parser.on(:current_timeout) do
        @current_timeout = @timeout = parser.timeout
      end
      parser.on(:timeout) do |tout|
        @timeout = tout
      end
      parser.on(:keep_alive_timeout) do |tout|
        @keep_alive_timeout = tout
      end
      parser.on(:error, &method(:on_parser_error))
    end

    def on_parser_error(request, error)
      case error
      when :http_1_1_required
        current_session = @current_session
        current_selector = @current_selector
        parser.close

        request.transition(:idle)
        current_session.__send__(:send_request, request, current_selector,
                                 @options.merge(ssl: { alpn_protocols: %w[http/1.1] })) do |other_conn|
          other_conn.merge(self)
        end
        return
      when OperationTimeoutError
        # request level timeouts should take precedence
        return unless request.active_timeouts.empty?
      end

      response = ErrorResponse.new(request, error)
      request.response = response
      request.emit_response(response)
    end

    def transition(nextstate)
      handle_transition(nextstate)
    rescue Errno::ECONNABORTED,
           Errno::ECONNREFUSED,
           Errno::ECONNRESET,
           Errno::EADDRNOTAVAIL,
           Errno::EHOSTUNREACH,
           Errno::ENETUNREACH,
           Errno::EHOSTDOWN,
           Errno::ENETDOWN,
           Errno::EINVAL,
           Errno::EPIPE,
           Errno::ENOENT,
           SocketError,
           IOError => e
      on_connect_error(e)
    rescue TLSError,
           Errno::ETIMEDOUT,
           ::HTTP2::Error::ProtocolError,
           ::HTTP2::Error::HandshakeError => e
      # connect errors, exit gracefully
      handle_error(e)
      handle_connect_error(e) if connecting?
      force_close
    end

    def handle_transition(nextstate)
      case nextstate
      when :idle
        @timeout = @current_timeout = @options.timeout.connect_timeout

        @connected_at = @response_received_at = nil
      when :open
        return if @state == :closed

        @io.connect
        close_sibling if @io.state == :connected

        return if @state == :closed || !@io.connected?

        @connected_at = Utils.now

        send_pending

        @timeout = @current_timeout = parser.timeout
        emit(:open)
      when :inactive
        return unless @state == :open
      when :closing
        return unless connecting? || @state == :open
      when :closed
        return unless @state == :closing && @write_buffer.empty?
      when :already_open
        nextstate = :open
        # the first check for given io readiness must still use a timeout.
        # connect is the reasonable choice in such a case.
        @timeout = @options.timeout.connect_timeout
        send_pending
      when :active
        return unless @state == :inactive

        nextstate = :open

        @timeout = @current_timeout = parser.timeout

        # activate
        @current_session.select_connection(self, @current_selector)
      end
      log(level: 3) { "#{@state} -> #{nextstate}" }
      @state = nextstate
      # post state change
      case nextstate
      when :inactive
        disconnect
      when :closing
        return if @write_buffer.empty?

        # try flushing termination handshakes
        consume
        @write_buffer.clear
      when :closed
        purge_after_closed

        # @fiber-switch-guard
        return unless no_more_requests?

        disconnect
      end
    end

    def force_purge
      return if @state == :closed

      @state = :closed
      @write_buffer.clear
      begin
        purge_after_closed
      rescue IOError
        # may be raised when closing the socket.
        # due to connection reuse / fiber scheduling, it may
        # have been reopened, to bail out in that case.
      end
    end

    def reset_ping_timer
      return unless @ping_timer

      @ping_timer.cancel
      @ping_timer = nil
    end

    def close_sibling
      sibling = @sibling

      return unless sibling

      @sibling = nil

      if sibling.io_connected?
        # sibling connected first, so it merges itself to the main sibling and force-closes itself.
        sibling.merge(self) if @main_sibling
        force_reset(true)
        return
      end

      if sibling.state == :closed
        # the main sibling closed and there are no pending requests, so just leave abruptly.
        force_reset(true) if !@main_sibling && @pending.empty?
        return
      end

      # self wins the race.
      merge(sibling) unless @main_sibling
      sibling.force_reset(true)
    end

    def purge_after_closed
      if @io
        @io.close

        # @fiber-switch-guard
        # due to fiber scheduler, multiple fibers may be listening on the same connection
        # and moving the state machine forward; in such cases, when the control flow reaches
        # this line, the io object may not be closed anymore.
        return unless @io&.can_disconnect?
      end
      @read_buffer.clear
      @timeout = nil
    end

    def initialize_type(uri, options)
      options.transport || begin
        case uri.scheme
        when "http"
          "tcp"
        when "https"
          "ssl"
        else
          raise UnsupportedSchemeError, "#{uri}: #{uri.scheme}: unsupported URI scheme"
        end
      end
    end

    # returns an HTTPX::Connection for the negotiated Alternative Service (or none).
    def build_altsvc_connection(alt_origin, origin, alt_params)
      # do not allow security downgrades on altsvc negotiation
      return if @origin.scheme == "https" && alt_origin.scheme != "https"

      altsvc = AltSvc.cached_altsvc_set(origin, alt_params.merge("origin" => alt_origin))

      # altsvc already exists, somehow it wasn't advertised, probably noop
      return unless altsvc

      return if @altsvc_connection

      alt_options = @options.merge(ssl: @options.ssl.merge(hostname: URI(origin).host))

      connection = @current_session.find_connection(alt_origin, @current_selector, alt_options)

      # advertised altsvc is the same origin being used, ignore
      return if connection == self

      connection.extend(AltSvc::ConnectionMixin) unless connection.is_a?(AltSvc::ConnectionMixin)

      @altsvc_connection = connection

      log(level: 1) { "#{origin}: alt-svc connection##{connection.object_id} established to #{alt_origin}" }

      connection.merge(self)
    rescue UnsupportedSchemeError
      altsvc["noop"] = true
      nil
    end

    def build_socket(addrs = nil)
      case @type
      when "tcp"
        TCP.new(peer, addrs, @options)
      when "ssl"
        SSL.new(peer, addrs, @options) do |sock|
          sock.ssl_session = @ssl_session
          sock.session_new_cb do |sess|
            @ssl_session = sess

            sock.ssl_session = sess
          end
        end
      when "unix"
        path = Array(addrs).first

        path = String(path) if path

        UNIX.new(peer, path, @options)
      else
        raise Error, "unsupported transport (#{@type})"
      end
    end

    def ping(_request)
      return if parser.waiting_for_ping?

      parser.ping

      return unless parser.waiting_for_ping?

      ping_timeout = @options.timeout.ping_timeout

      @ping_timer = @current_selector.after(ping_timeout) do
        log(level: 3) { "ping timeout expired..." }
        error = PingTimeoutError.new(ping_timeout, "Timed out after #{ping_timeout} seconds")
        on_error(error)
      end

      call
    end

    def pong
      reset_ping_timer
      @response_received_at = Utils.now
      @no_more_requests_counter = 0
      send_pending
    end

    def no_more_selector_check
      return if @current_selector

      raise Error, "request has been resend to an out-of-session connection, and this " \
                   "should never happen!!! Please report this error! " \
                   "(state:#{@state}, " \
                   "parser?:#{!!@parser}, " \
                   "bytes in write buffer?:#{!@write_buffer.empty?}, " \
                   "cloned?:#{@cloned}, " \
                   "sibling?:#{!!@sibling}, " \
                   "coalesced?:#{coalesced?})"
    end

    def clear_pending_requests
      @pending.clear
    end

    # true when there are no more pending nor inflight (in parser) requests
    def no_more_requests?
      @pending.empty? && (
        connecting? ||
        @parser.nil? ||
        !@parser.respond_to?(:no_more_requests?) ||
        @parser.no_more_requests?
      )
    end

    alias_method :no_requests_to_handle?, :no_more_requests?
    # recover internal state and emit all relevant error responses when +error+ was raised.
    # this takes an optiona +request+ which may have already been handled and can be opted out
    # in the state recovery process.
    def handle_error(error, request = nil)
      if request
        response = ErrorResponse.new(request, error)
        request.response = response
        request.emit_response(response)
      end

      if (parser = @parser) && parser.respond_to?(:handle_error)
        # parser.handle_error may disconnect the connection
        parser.handle_error(error, request)
      else
        while (req = @pending.shift)
          next if request && req == request

          resp = ErrorResponse.new(req, error)
          req.response = resp
          req.emit_response(resp)
        end
      end
    end

    # plugins may call these on other connections (ex: connections tunneled by another connection).
    protected :no_requests_to_handle?, :handle_error

    def set_request_timeouts(request)
      set_request_write_timeout(request)
      set_request_read_timeout(request)
      set_request_request_timeout(request)
      set_request_total_request_timeout(request)
    end

    def set_connection_timeouts(request)
      set_connecting_request_timeout(request)
      set_connecting_total_request_timeout(request)
    end

    def set_request_read_timeout(request)
      read_timeout = request.read_timeout

      return if read_timeout.nil? || read_timeout.infinite?

      set_request_timeout(:read_timeout, request, read_timeout, :done, :response) do
        read_timeout_callback(request, read_timeout)
      end
    end

    def set_request_write_timeout(request)
      write_timeout = request.write_timeout

      return if write_timeout.nil? || write_timeout.infinite?

      set_request_timeout(:write_timeout, request, write_timeout, :headers, %i[done response]) do
        write_timeout_callback(request, write_timeout)
      end
    end

    def set_request_request_timeout(request)
      request_timeout = request.request_timeout

      return if request_timeout.nil? || request_timeout.infinite?

      set_request_timeout(:request_timeout, request, request_timeout, :headers, :complete) do
        read_timeout_callback(request, request_timeout, RequestTimeoutError)
      end
    end

    def write_timeout_callback(request, timeout)
      return if request.state == :done

      @write_buffer.clear
      error = WriteTimeoutError.new(request, nil, timeout)

      request.handle_error(error)
    end

    def read_timeout_callback(request, timeout, error_type = ReadTimeoutError)
      response = request.response

      return if response && response.finished?

      @write_buffer.clear
      error = error_type.new(request, response, timeout)

      request.handle_error(error)
    end

    def set_request_total_request_timeout(request)
      return if request.started?

      total_request_timeout = request.total_request_timeout

      return if total_request_timeout.nil? || total_request_timeout.infinite?

      set_request_timeout(:total_request_timeout, request, total_request_timeout, :headers, :complete) do
        read_timeout_callback(request, total_request_timeout, TotalRequestTimeoutError)
      end
    end

    def set_request_timeout(label, request, timeout, start_event, finish_events, &callback)
      return if request.active_timeouts.any? { |timer| timer.label == label }

      request.set_timeout_callback(start_event) do
        no_more_selector_check

        timer = @current_selector.after(timeout, callback)
        timer.label = label
        request.active_timeouts << timer

        Array(finish_events).each do |event|
          # clean up request timeouts if the connection errors out
          request.set_timeout_callback(event) do
            timer.cancel
            request.active_timeouts.delete(timer)
          end
        end
      end
    end

    def set_connecting_request_timeout(request)
      request_timeout = request.request_timeout

      return if request_timeout.nil? || request_timeout.infinite?

      set_connection_timeout(:request_timeout, request, request_timeout, :connecting, :complete) do
        read_timeout_callback(request, request_timeout, RequestTimeoutError)
      end
    end

    def set_connecting_total_request_timeout(request)
      return if request.started?

      total_request_timeout = request.total_request_timeout

      return if total_request_timeout.nil? || total_request_timeout.infinite?

      set_connection_timeout(:total_request_timeout, request, total_request_timeout, :connecting, :complete) do
        read_timeout_callback(request, total_request_timeout, TotalRequestTimeoutError)
      end
    end

    def set_connection_timeout(label, request, timeout, start_event, finish_events, &callback)
      cb = once(start_event) do
        no_more_selector_check

        timer = @current_selector.after(timeout, callback)
        timer.label = label
        request.active_timeouts << timer

        Array(finish_events).each do |event|
          # clean up request timeouts if the connection errors out
          request.set_timeout_callback(event) do
            timer.cancel
            request.active_timeouts.delete(timer)
          end
        end
      end

      request.once(:idle) do
        callbacks(start_event).delete(cb)
      end
    end

    def parser_type(protocol)
      case protocol
      when "h2" then @options.http2_class
      when "http/1.1" then @options.http1_class
      else
        raise Error, "unsupported protocol (##{protocol})"
      end
    end
  end
end
