# frozen_string_literal: true

module HTTPX
  class StreamResponse
    attr_reader :request

    def initialize(request, session)
      @request = request
      @options = @request.options
      @session = session
      @on_chunk = @chunk_source = nil
      # chunks pulled from the source, but not consumed yet.
      @buffered_chunks = []
    end

    def each(&block)
      return enum_for(__method__) unless block

      if @chunk_source || !@buffered_chunks.empty? || @request.response
        # streaming already started, let's finish it
        while (chunk = next_chunk)
          block.call(chunk)
        end

        return
      end

      drive(&block)
    end

    def each_line(&block)
      return enum_for(__method__) unless block

      line = "".b

      each do |chunk|
        line << chunk

        while (idx = line.index("\n"))
          if idx.zero?
            yield ""
          else
            yield line.byteslice(0..(idx - 1))
          end

          line = line.byteslice((idx + 1)..-1)
        end
      end

      yield line unless line.empty?
    end

    # overrides HTTPX::Response#read in a streamable manner, i.e. socket is only consumed when #read is called.
    def read(length = nil, outbuf = nil)
      raise ArgumentError, "negative length #{length} given" if length&.negative?

      buffer = "".b

      if length.nil?
        while (chunk = next_chunk)
          buffer << chunk
        end
      else
        while buffer.bytesize < length && (chunk = next_chunk)
          buffer << chunk
        end

        if buffer.bytesize > length
          @buffered_chunks.unshift(buffer.byteslice(length..-1))
          buffer = buffer.byteslice(0, length)
        end
      end

      buffer = outbuf.replace(buffer) if outbuf

      return buffer if length.nil? || length.zero?

      buffer.empty? ? nil : buffer
    end

    # This is a ghost method. It's to be used ONLY internally, when processing streams
    def on_chunk(chunk)
      raise NoMethodError unless @on_chunk

      @on_chunk.call(chunk)
    end

    # simplecov:disable
    def inspect
      "#<#{self.class}:#{object_id}>"
    end
    # simplecov:enable

    def to_s
      if @request.response
        @request.response.to_s
      else
        @buffered_chunks.join
      end
    end

    private

    # sends the request, and hands the response payload chunks over to +block+, as they're received.
    def drive(&block)
      @request.stream = self

      begin
        @on_chunk = block

        response = @session.request(@request)

        response.raise_for_status
      ensure
        @on_chunk = nil
      end
    end

    # returns the next chunk of the payload, or +nil+ when there are no more chunks.
    def next_chunk
      return @buffered_chunks.shift unless @buffered_chunks.empty?

      pull_chunk
    end

    # pulls the next chunk from the chunk source, starting it if necessary.
    def pull_chunk
      unless (source = @chunk_source)
        # the response has been fully processed already.
        return if @request.response

        source = @chunk_source = chunk_source
      end

      source.next
    rescue StopIteration
      @chunk_source = nil
      nil
    end

    # the enumerator from which chunks are pulled one at a time.
    def chunk_source
      Enumerator.new do |y|
        drive { |chunk| y << chunk }
      end
    end

    def response
      @request.response || begin
        while (chunk = pull_chunk)
          @buffered_chunks << chunk
          break if @request.response
        end
        @request.response
      end
    end

    def respond_to_missing?(meth, include_private)
      if (response = @request.response)
        response.respond_to_missing?(meth, include_private)
      else
        @options.response_class.method_defined?(meth) || (include_private && @options.response_class.private_method_defined?(meth))
      end || super
    end

    def method_missing(meth, ...)
      return super unless response.respond_to?(meth)

      response.__send__(meth, ...)
    end
  end

  module Plugins
    #
    # This plugin adds support for streaming a response (useful for i.e. "text/event-stream" payloads).
    #
    # https://gitlab.com/os85/httpx/wikis/Stream
    #
    module Stream
      STREAM_REQUEST_OPTIONS = { timeout: { operation_timeout: 60 }.freeze }.freeze

      def self.extra_options(options)
        options.merge(
          stream: false,
          timeout: { operation_timeout: 60 },
          stream_response_class: Class.new(StreamResponse, &Options::SET_TEMPORARY_NAME).freeze
        )
      end

      # adds support for the following options:
      #
      # :stream :: whether the request to process should be handled as a stream (defaults to <tt>false</tt>).
      # :stream_response_class :: Class used to build the stream response object.
      module OptionsMethods
        def extend_with_plugin_classes(pl)
          return super unless defined?(pl::StreamResponseMethods)

          @stream_response_class = @stream_response_class.dup
          Options::SET_TEMPORARY_NAME[@stream_response_class, pl]
          @stream_response_class.__send__(:include, pl::StreamResponseMethods) if defined?(pl::StreamResponseMethods)

          super
        end

        private

        def option_stream(val)
          val
        end

        def option_stream_response_class(value)
          value
        end
      end

      module InstanceMethods
        def request(*args, **options)
          # @type ivar @options: streamOptions
          if args.first.is_a?(Request)
            requests = args

            request = requests.first

            unless request.options.stream && !request.stream
              if options[:stream]
                warn "passing `stream: true` with a request object is not supported anymore. " \
                     "You can instead build the request object with `stream :true`"
              end
              return super
            end
          else
            return super unless options[:stream]

            requests = build_requests(*args, options)

            request = requests.first
          end

          raise Error, "only 1 response at a time is supported for streaming requests" unless requests.size == 1

          @options.stream_response_class.new(request, self)
        end

        def build_request(verb, uri, params = EMPTY_HASH, options = @options)
          return super unless params[:stream]

          super(verb, uri, params, options.merge(STREAM_REQUEST_OPTIONS.merge(stream: true)))
        end
      end

      module RequestMethods
        attr_accessor :stream

        def initialize(*)
          super
          @stream = nil
        end
      end

      module ResponseMethods
        def stream
          # @type ivar @request: streamRequest
          request = @request.root_request if @request.respond_to?(:root_request)
          request ||= @request

          request.stream
        end
      end

      module ResponseBodyMethods
        def initialize(*)
          # @type ivar @response: streamResponse
          super
          @stream = @response.stream
        end

        def write(chunk)
          return super unless @stream

          return 0 if chunk.empty?

          # the stream plugin does not enforce :max_response_body_size.
          chunk = decode_chunk(chunk, Float::INFINITY)

          @stream.on_chunk(chunk.dup)

          chunk.bytesize
        end

        private

        def transition(*)
          return if @stream

          super
        end
      end
    end
    register_plugin :stream, Stream
  end
end
