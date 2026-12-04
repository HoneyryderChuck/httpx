# frozen_string_literal: true

module HTTPX
  module Plugins
    module H2Proxy
      # IO extensions.
      module TunnelIO
        def initialize(origin, options, tunnel)
          super(origin, [], options)
          @tunnel = tunnel
          @stream_io = nil
        end

        # the stream becomes the underlying IO (TLS restarts over a new stream).
        def stream_io=(io)
          @stream_io = @io = io
          @state = :connected
        end

        # closing the IO ends the CONNECT stream.
        def close
          stream_io = @stream_io

          super if @io
          @state = :closed

          return unless stream_io

          stream_io.close
          @stream_io = nil
          @tunnel.io_closed
        end

        def pending
          @stream_io&.pending || 0
        end

        def to_io
          raise Error, "tunnels can't be selected on"
        end
      end
    end
  end
end
