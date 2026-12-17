# frozen_string_literal: true

module HTTPX
  module Plugins
    module H2Proxy
      # Quacks like a nonblocking socket to conform with OpenSSL::SSL::SSLSocket's IO-like interface,
      # on top of an HTTP2::Stream.
      class StreamIO
        MAX_BUFFERED = 65_535

        attr_reader :stream

        def initialize(stream, buffer_size, parent)
          @stream = stream
          @parent = parent
          @rbuf = Buffer.new(buffer_size)
          @eof = @closed = false

          stream.on(:data) do |data|
            if @closed
              # nothing reads from a closed tunnel.
              cancel
            else
              @rbuf << data
            end
          end
          stream.on(:half_close) { @eof = true }
          stream.on(:close) { @eof = @closed = true }
        end

        def read_nonblock(maxlen, buffer = nil, exception: true)
          if @rbuf.empty?
            return if @eof
            raise IO::EAGAINWaitReadable, "no data in the stream" if exception

            return :wait_readable
          end

          chunk = @rbuf.byteslice(0, maxlen) #: String
          @rbuf.shift!(maxlen)
          return chunk unless buffer

          buffer.replace(chunk)
        end

        def write_nonblock(data, exception: true)
          raise IOError, "stream closed" if @closed

          # wait for the peer's flow-control window, or for the proxy connection to be able to send
          if @stream.buffered_amount >= MAX_BUFFERED || !@parent.tunnel_writable?
            raise IO::EAGAINWaitWritable, "tunnel not writable" if exception

            return :wait_writable
          end

          # a copy must be sent, as the stream may hold on to and slice the payload.
          bytes = data.is_a?(Buffer) ? data.bytes : data.b
          size = bytes.bytesize
          @stream.data(bytes, end_stream: false)
          size
        end

        # number of received bytes not yet read.
        def pending
          @rbuf.bytesize
        end

        def close
          return if @closed

          @closed = true
          @rbuf.clear

          return if %i[closed half_closed_local].include?(@stream.state)

          @stream.data("", end_stream: true)
        rescue ::HTTP2::Error::Error
          # parent connection already gone.
        end

        # resets the stream, discarding whatever the peer may still send.
        def cancel
          @closed = true
          @rbuf.clear

          return if @stream.closed?

          @stream.cancel
        rescue ::HTTP2::Error::Error
          # parent connection already gone.
        end

        def closed?
          @closed
        end

        # only called from the blocking SSLSocket APIs, which are never used here.
        def wait_readable(_ = nil)
          raise NotImplementedError, "stream IO is driven by the proxy connection"
        end
        alias_method :wait_writable, :wait_readable
      end
    end
  end
end
