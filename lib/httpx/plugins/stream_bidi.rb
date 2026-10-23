# frozen_string_literal: true

module HTTPX
  module Plugins
    #
    # This plugin adds support for bidirectional HTTP/2 streams.
    #
    # https://gitlab.com/os85/httpx/wikis/StreamBidi
    #
    # It is required that the request body allows chunk to be buffered, (i.e., responds to +#<<(chunk)+).
    module StreamBidi
      # Extension of the Connection::HTTP2 class, which adds functionality to
      # deal with a request that can't be drained and must be interleaved with
      # the response streams.
      #
      # The streams keeps send DATA frames while there's data; when they're ain't,
      # the stream is kept open; it must be explicitly closed by the end user.
      #
      module HTTP2Methods
        def interests
          # @type ivar @options: streamBidiOptions
          ints = super

          # signals :w when there are request chunks to send.
          return ints unless @options.stream && @streams.any? { |request, _| request.chunks_pending? }

          ints.nil? || ints == :w ? :w : :rw
        end

        private

        # when there ain't more chunks to send, and the request hasn't been closed, it waits for more chunks to be buffered.
        def join_body(stream, request)
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          super

          return if request.closed? || request.drain_error

          request.transition(:waiting_for_chunk)
          throw(:buffer_full)
        end

        # sets end-stream flag when the request is closed.
        def end_stream?(request, next_chunk)
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          request.closed? && next_chunk.nil?
        end
      end

      # Proxy to wake up the session main loop when one
      # of the connections has buffered data to write. It abides by the HTTPX::_Selectable API,
      # which allows it to be registered in the selector alongside actual HTTP-based
      # HTTPX::Connection objects.
      class Signal
        attr_reader :error

        def initialize
          @closed = false
          @error = nil
          @pipe_read, @pipe_write = IO.pipe
        end

        def state
          @closed ? :closed : :open
        end

        def closed_for_select?
          @closed
        end

        # noop
        def log(**, &_); end

        def to_io
          @pipe_read.to_io
        end

        def wakeup
          return if @closed

          @pipe_write.write_nonblock("\0", exception: false)
        rescue IOError, Errno::EPIPE
          # pipe was closed
          nil
        end

        def call
          return if @closed

          @pipe_read.read_nonblock(4096, exception: false)
        end

        def initial_call; end

        def interests
          return if @closed

          :r
        end

        def timeout; end

        def inflight?
          !@closed
        end

        def force_close(*)
          terminate
        end

        def terminate
          return if @closed

          @pipe_write.close
          @pipe_read.close
          @closed = true
        end

        def on_error(error)
          @error = error
          terminate
        end

        alias_method :on_io_error, :on_error

        # noop (the owner connection will take of it)
        def handle_socket_timeout(interval); end
      end

      class << self
        def load_dependencies(klass)
          klass.plugin(:stream)
        end

        def extra_options(options)
          options.merge(fallback_protocol: "h2")
        end
      end

      module InstanceMethods
        def initialize(*)
          @signal = Signal.new
          super
        end

        def close(selector = Selector.new)
          @signal.terminate
          selector.deregister(@signal)
          super
        end

        def select_connection(connection, selector)
          return super unless connection.options.stream

          super
          selector.register(@signal)
          connection.signal = @signal
        end

        def deselect_connection(connection, *)
          return super unless connection.options.stream

          super

          connection.signal = nil
        end

        private

        def send_request(request, *)
          request.signal = @signal if request.options.stream

          super
        end
      end

      module RequestMethods
        attr_writer :signal

        def initialize(*)
          super
          @closed = @close_requested = false
          # Request chunks are buffered in a queue, from which the connection pulls them once the selector loop
          # is woken up.
          @chunks = Thread::Queue.new
          @signal = nil
        end

        def initialize_dup(orig)
          super
          @closed = @close_requested = false
          @chunks = Thread::Queue.new
          @signal = nil
        end

        # whether the end of the stream has been sent.
        def closed?
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          @closed
        end

        def can_buffer?
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          super && (@state != :waiting_for_chunk || !@chunks.empty?)
        end

        # whether chunks were buffered while waiting for them.
        def chunks_pending?
          @state == :waiting_for_chunk && !@chunks.empty?
        end

        # overrides state management transitions to introduce an intermediate
        # +:waiting_for_chunk+ state, which the request transitions to once payload
        # is buffered.
        def transition(nextstate)
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          case nextstate
          when :idle
            # the request is going to be resent: if the end of the stream was already sent, it must be sent again.
            if @closed
              @closed = false
              @chunks << :eostream
            end
          when :waiting_for_chunk
            return unless @state == :body
          when :body
            # HACK: to allow super to pass through
            @state = :headers if @state == :waiting_for_chunk
          end

          super
        end

        # buffers +chunk+ to be sent; it can be called from any thread or fiber.
        def <<(chunk)
          # nothing can be sent after the end of the stream.
          return self if @close_requested

          @chunks << chunk.dup

          flush_chunks

          self
        end

        # buffers the end of the stream.
        def close
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          return if @close_requested

          @close_requested = true

          @chunks << :eostream

          flush_chunks
        end

        # drains the body passed on initialization first, then the buffered chunks.
        def drain_body
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          chunk = super

          return chunk if chunk

          return if @chunks.empty?

          chunk = @chunks.pop

          return chunk unless chunk == :eostream

          @closed = true

          # last chunk, which ends the stream
          "".b
        end

        private

        # sends the buffered chunks right away, whenever the connection allows it.
        def flush_chunks
          connection = @connection

          return if connection && connection.flush_chunks && @chunks.empty?

          @signal&.wakeup
        end
      end

      module RequestBodyMethods
        def initialize(*, **)
          # @type ivar @options: streamBidiOptions
          super

          return unless @options.stream

          @headers.delete("content-length")

          return unless @body

          return if @body.is_a?(Transcoder::Body::Encoder)

          raise Error, "bidirectional streams only allow the usage of the `:body` param to set request bodies." \
                       "You must encode it yourself if you wish to do so."
        end

        def empty?
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          false
        end
      end

      module ConnectionMethods
        attr_writer :signal

        def initialize(*)
          super
          @consuming = false
          @consumer_thread = nil
        end

        def call
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream && (error = @signal.error)

          on_error(error)
        end

        # writes buffered request chunks to the socket, without waiting for the selector loop to do it.
        def flush_chunks
          # can only be done from the thread driving the connection, when the connection is
          # not being processed.
          return false unless @state == :open && !@consuming && Thread.current.equal?(@consumer_thread)

          log(level: 2) { "flushing buffered request chunks..." }

          # moves buffered chunks into the write buffer
          parser.consume

          until @write_buffer.empty?
            siz = @io.write(@write_buffer)

            # socket buffer full or closed.
            break unless siz&.positive?
          end

          @write_buffer.empty?
        rescue IOError, SystemCallError
          false
        end

        private

        # keeps track of the thread driving the connection, and of whether it is being processed.
        def consume
          # @type ivar @options: streamBidiOptions
          return super unless @options.stream

          consuming = @consuming
          @consuming = true
          @consumer_thread = Thread.current

          begin
            super
          ensure
            @consuming = consuming
          end
        end
      end
    end
    register_plugin :stream_bidi, StreamBidi
  end
end
