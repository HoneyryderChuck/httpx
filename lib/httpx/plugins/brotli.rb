# frozen_string_literal: true

module HTTPX
  module Plugins
    module Brotli
      class Error < HTTPX::Error; end

      class Deflater < Transcoder::Deflater
        def initialize(body)
          @compressor = ::Brotli::Compressor.new
          super
        end

        def deflate(chunk)
          return @compressor.process(chunk) << @compressor.flush if chunk

          @compressor.finish
        end
      end

      class Inflater
        # max amount of bytes inflated in one step, when the output size is limited.
        OUTPUT_BUFFER_LIMIT = 16 * 1024

        def initialize(bytesize)
          @inflater = ::Brotli::Decompressor.new
          @bytesize = bytesize
        end

        # inflates +chunk+. When +max_bytesize+ is given, inflating is done in steps, and it stops as soon as
        # the output exceeds it (the output returned will then be bigger than +max_bytesize+, and incomplete).
        # Slicing the input would not bound the output here (brotli has no bound on its expansion ratio), so
        # this relies on the decompressor's :output_buffer_limit option (available since brotli 0.8.0).
        def call(chunk, max_bytesize = Float::INFINITY)
          if max_bytesize == Float::INFINITY
            buffer = @inflater.process(chunk)
          else
            buffer = @inflater.process(chunk, output_buffer_limit: OUTPUT_BUFFER_LIMIT)
            until buffer.bytesize > max_bytesize || @inflater.can_accept_more_data || @inflater.finished?
              buffer << @inflater.process("", output_buffer_limit: OUTPUT_BUFFER_LIMIT)
            end
            # no point in finishing a stream which was cut short
            return buffer if buffer.bytesize > max_bytesize
          end

          @bytesize -= chunk.bytesize
          raise Error, "Unexpected end of compressed stream" if @bytesize <= 0 && !@inflater.finished?

          buffer
        end
      end

      module RequestBodyClassMethods
        def initialize_deflater_body(body, encoding)
          return Brotli.encode(body) if encoding == "br"

          super
        end
      end

      module ResponseBodyClassMethods
        def initialize_inflater_by_encoding(encoding, response, **kwargs)
          return Brotli.decode(response, **kwargs) if encoding == "br"

          super
        end
      end

      module_function

      def load_dependencies(*)
        gem "brotli", ">= 0.8.0"
        require "brotli"
      end

      def self.extra_options(options)
        supported_compression_formats = (%w[br] + options.supported_compression_formats).freeze
        options.merge(
          supported_compression_formats: supported_compression_formats,
          headers: options.headers_class.new(options.headers.merge("accept-encoding" => supported_compression_formats))
        )
      end

      def encode(body)
        Deflater.new(body)
      end

      def decode(response, bytesize: nil)
        bytesize ||= response.headers.key?("content-length") ? response.headers["content-length"].to_i : Float::INFINITY
        Inflater.new(bytesize)
      end
    end
    register_plugin :brotli, Brotli
  end
end
