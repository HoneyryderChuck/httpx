# frozen_string_literal: true

module HTTPX
  module Plugins
    module H2Proxy
      # Abstracts the +connection+ tunnel to +origin+ running on top of the proxy HTTP/2 stream.
      # It sorta-kinda quacks like a HTTPX::Connection (it does build an internal one in +@connection+),
      # in the sense that the top-level connection proxies most of its calls to the respective tunnel.
      class Tunnel
        include Loggable

        using URIExtensions

        attr_reader :origin, :connection, :state

        def initialize(parent, origin, options)
          @parent = parent
          @origin = origin
          @options = options
          @state = :idle
          @stream = @stream_io = nil

          @io = (origin.scheme == "https" ? TunnelSSL : TunnelTCP).new(origin, options, self)
          @connection = options.tunnel_connection_class.new(origin, options)
          @connection.tunnel_io = @io
        end

        # opens the CONNECT stream (as soon as the proxy connection can).
        def open(parser)
          return unless @state == :idle && !@connection.pending.empty? && parser.can_open_tunnel?

          headers = {
            ":method" => "CONNECT",
            ":authority" => "#{@origin.host}:#{@origin.port}",
          }
          proxy_options = @parent.options
          proxy_options.proxy_headers&.each { |field, value| headers[field] = value }
          proxy = proxy_options.proxy
          if proxy.scheme == "basic" && (authorization = proxy.authenticate)
            headers["proxy-authorization"] = authorization
          end

          @stream = stream = parser.open_tunnel(headers)
          @stream_io = StreamIO.new(stream, @options.buffer_size, @parent)
          stream.on(:headers) { |h| on_headers(h) if stream.equal?(@stream) }
          stream.on(:data) { |_| @parent.tunnel_activity }
          stream.on(:close) { |error| on_close(error) if stream.equal?(@stream) }
          @state = :connecting
          log(level: 1) { "#{stream.id}: CONNECT #{headers[":authority"]}..." }
        rescue ::HTTP2::Error::StreamLimitExceeded
          # retry when a stream frees up
          nil
        end

        def send(request)
          attach
          @connection.send(request)
        end

        # moves the tunneled connection forward (TLS handshake, sending requests, reading responses).
        def call
          return unless @state == :connected

          attach
          @connection.call
        end

        # tunnels only ever wait on the proxy connection to read.
        def interests
          :r unless no_more_requests?
        end

        def no_more_requests?
          @state == :closed || @connection.no_more_requests?
        end

        def pending_count
          @state == :closed ? 0 : @connection.pending_count
        end

        def closed?
          @state == :closed
        end

        def close
          prevstate = @state

          return if prevstate == :closed

          @state = :closed
          @connection.close if prevstate == :connected
          @stream_io&.close
        end

        # the proxy connection failed: closes the tunnel, yielding the connection so that the proxy
        # connection fails the requests going through it.
        def on_parent_error
          prevstate = @state

          return if prevstate == :closed

          @state = :closed

          yield @connection

          @connection.close if prevstate == :connected
          @stream_io&.close
        end

        def io_closed
          return unless @state == :connected

          log(level: 1) { "#{@stream&.id}: tunnel to #{@origin.authority} closed by the client" }
          @state = :idle
          @stream = @stream_io = nil
        end

        private

        # the tunneled connection shares the proxy connection's selector (for timers) and session.
        def attach
          @connection.current_selector = @parent.current_selector
          @connection.current_session = @parent.current_session
        end

        def on_headers(headers)
          return unless @state == :connecting

          @parent.tunnel_activity
          log(level: 1, color: :yellow) do
            headers.map { |k, v| "#{@stream.id}: <- HEADER: #{k}: #{k == ":status" ? v : log_redact_headers(v)}" }.join("\n")
          end

          status = headers.to_h[":status"]

          if status == "200"
            @state = :connected
            @io.stream_io = @stream_io
          else
            fail_requests(ProxyError.new("CONNECT to #{@origin.authority} failed with status #{status}"))
            @stream_io&.cancel
          end
        end

        def on_close(error)
          prev_state = @state
          @state = :closed
          return if prev_state == :closed

          error_message = "proxy closed the tunnel to #{@origin.authority}"
          error_message += " (#{error})" if error
          ex = ProxyError.new(error_message)

          if prev_state == :connected
            # tunnel closed by the proxy: let the connection fail whatever it is waiting on.
            @connection.call
            @connection.on_error(ex) unless @connection.no_more_requests?
          else
            fail_requests(ex)
          end
        end

        def fail_requests(error)
          @state = :closed
          @connection.on_error(error)
        end
      end
    end
  end
end
