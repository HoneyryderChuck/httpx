# frozen_string_literal: true

module HTTPX
  module Plugins
    #
    # This plugin implements multiplexed HTTP/2 CONNECT tunneling: a single HTTP/2 connection to the
    # proxy carries the tunnels to *all* proxied origins (RFC 9113, section 8.5) .
    #
    # This is the high level description of the components which enable it:
    #
    # H2Proxy::Tunnel :: one per origin, top-level connection holds potentially many of these. Requests
    #                  are sent there. Tunnels have no socket.
    # H2Proxy::StreamIO :: Wraps the HTTP2::Stream for a given origin, and implements the APIs required by
    #                      OpenSSL::SSL::SSLSocket when used with an IO-like object.
    #
    # (to *forward* plaintext requests through an HTTP/2 proxy instead, use the `:proxy plugin` with
    # `fallback_protocol: "h2"`).
    #
    #   HTTPX.plugin(:h2_proxy).with_proxy(uri: "http://proxy:80").get("https://example.com")
    #
    # https://gitlab.com/os85/httpx/wikis/Proxy#http2-proxy
    #
    module H2Proxy
      class << self
        def load_dependencies(klass)
          unless SSL::IO_LIKE_SUPPORTED
            raise Error, "the h2_proxy plugin requires openssl gem version #{SSL::IO_LIKE_MIN_VERSION} or higher " \
                         "(current: #{OpenSSL::VERSION})"
          end

          klass.plugin(:proxy)

          require_relative "h2_proxy/stream_io"
          require_relative "h2_proxy/tunnel_io"
          require_relative "h2_proxy/tunnel_tcp"
          require_relative "h2_proxy/tunnel_ssl"
          require_relative "h2_proxy/tunnel"
        end

        # the plugin's own OptionsMethods#extend_with_plugin_classes only kicks in for plugins loaded
        # after it, so the initial tunnel connection class is set here.
        def extra_options(options)
          options.merge(tunnel_connection_class: tunnel_connection_class(options.connection_class, self))
        end

        def tunnel_connection_class(connection_class, pl)
          klass = connection_class.dup
          Options::SET_TEMPORARY_NAME[klass, pl]
          klass.__send__(:include, TunnelConnectionMethods)
          klass
        end

        def subplugins
          {
            fiber_concurrency: FiberConcurrencyH2Proxy,
          }
        end
      end

      # adds support for the following options:
      #
      # :tunnel_connection_class :: class of the connection running inside each tunnel.
      module OptionsMethods
        def extend_with_plugin_classes(pl)
          super

          @tunnel_connection_class = H2Proxy.tunnel_connection_class(@connection_class, pl)
        end

        private

        def option_tunnel_connection_class(val)
          val
        end
      end

      # Methods of the connection inside the Tunnel. Its +io+ is file-descriptor-less, it never reaches
      # the selector.
      module TunnelConnectionMethods
        def tunnel_io=(io)
          @io = io
        end

        def disconnect # rubocop:disable Naming/PredicateMethod
          false
        end
      end

      module HTTP2Methods
        def can_open_tunnel?
          !@connection.closed? &&
            !@buffer.full? &&
            !waiting_for_ping? && # do not open streams if waiting for PING ack
            (@handshake_completed || !@wait_for_handshake)
        end

        def open_tunnel(headers)
          stream = @connection.new_stream
          stream.headers(headers, end_stream: false)
          stream
        end
      end

      # The role of a connection holding an h2 proxy is to assign each request to the respective
      # tunnel (per origin). Each tunnel will then manage the meta-connection (backed by the HTTP/2
      # stream).
      module ConnectionMethods
        using URIExtensions

        def initialize(*)
          super
          @tunnels = {}
        end

        # `enable_proxy_tunnel: false` falls back to the `:proxy` plugin behaviour.
        def h2_proxy?
          @options.proxy && @options.enable_proxy_tunnel != false
        end

        def mergeable?(*)
          return false if h2_proxy?

          super
        end

        def coalescable?(*)
          return false if h2_proxy?

          super
        end

        def send(request)
          return super unless h2_proxy?

          transition(:active) if @state == :inactive

          tunnel = tunnel_for(request.uri)

          if @parser && keep_alive_expired?
            # same as the core connection: the proxy may have closed the connection meanwhile,
            # so ping for availability before letting tunnels write into it.
            log(level: 3) { "keep alive timeout expired, pinging proxy connection..." }
            request.ping!
            tunnel.send(request)
            ping(request)
            return
          end

          tunnel.send(request)

          # tunnels are otherwise driven when the proxy connection reads or writes.
          drive_tunnels if @state == :open && @parser && tunnel_writable?
        end

        # whether tunnels can buffer frames in the proxy connection.
        def tunnel_writable?
          return false if @write_buffer.full?

          parser = @parser

          !parser || !parser.waiting_for_ping?
        end

        # traffic in a tunnel means that the proxy connection is alive.
        def tunnel_activity
          @response_received_at = Utils.now
        end

        def interests
          ints = super

          return ints unless h2_proxy? && @state == :open && @tunnels.each_value.any?(&:interests)

          # the parser may not know about tunnel frames waiting to be flushed (ex: under the
          # :fiber_concurrency plugin, it only accounts for its own requests).
          return :rw unless @write_buffer.empty?

          ints.nil? || ints == :r ? :r : :rw
        end

        # requests going through tunnels are pending in the tunneled connections: they're accounted
        # for here as well.

        def no_more_requests?
          super && @tunnels.each_value.all?(&:no_more_requests?)
        end

        def pending_count
          @tunnels.each_value.sum(super, &:pending_count)
        end

        def close
          @tunnels.each_value(&:close) if h2_proxy?

          super
        end

        protected

        def no_requests_to_handle?
          super && @tunnels.each_value.all? { |tunnel| tunnel.closed? || tunnel.connection.no_requests_to_handle? }
        end

        def handle_error(error, request = nil)
          super

          return unless h2_proxy? && request.nil?

          @tunnels.each_value { |tunnel| tunnel.on_parent_error { |conn| conn.handle_error(error) } }
          @tunnels.clear
        end

        private

        # the proxy connection accepts requests to any (proxied) origin.
        def match_origin?(uri)
          return super unless h2_proxy?

          true
        end

        def tunnel_for(uri)
          origin = uri.origin

          tunnel = @tunnels[origin]

          return tunnel if tunnel && !tunnel.closed?

          @tunnels[origin] = Tunnel.new(self, Utils.to_uri(origin), @options.merge(proxy: nil))
        end

        # no proxy negotiation on connect: requests are tunneled per origin, inside the connection.
        def proxy_connect?
          !h2_proxy? && super
        end

        def send_pending
          super

          drive_tunnels if h2_proxy? && @state == :open
        end

        # calls into each tunnel, tries to buffer frames
        def drive_tunnels # rubocop:disable Naming/PredicateMethod
          return false if @tunnels.empty?

          parser = @parser

          return false unless parser

          bytes_before = @write_buffer.bytesize

          @tunnels.delete_if do |_, tunnel|
            tunnel.open(parser)
            tunnel.call
            tunnel.closed? && tunnel.connection.pending.empty?
          end

          @write_buffer.bytesize != bytes_before
        end

        def build_parser(*)
          return super unless h2_proxy?

          super("h2")
        end

        def purge_after_closed
          super

          return unless h2_proxy?

          @tunnels.each_value(&:close)
          @tunnels.clear
        end
      end
    end

    # with the :fiber_concurrency plugin (loaded by :persistent), the proxy connection works on behalf
    # of the fibers which sent requests through its tunnels.
    module FiberConcurrencyH2Proxy
      module ConnectionMethods
        def current_context?
          super || @tunnels.each_value.any? { |tunnel| !tunnel.closed? && tunnel.connection.current_context? }
        end

        def pending_count
          @tunnels.each_value.sum(super, &:pending_count)
        end

        protected

        def no_requests_to_handle?
          super && @tunnels.each_value.all? { |tunnel| tunnel.closed? || tunnel.connection.no_requests_to_handle? }
        end

        def backlog?
          super || @tunnels.each_value.any? { |tunnel| !tunnel.closed? && tunnel.connection.backlog? }
        end
      end
    end

    register_plugin :h2_proxy, H2Proxy
  end
end
