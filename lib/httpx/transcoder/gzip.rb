# frozen_string_literal: true

require "zlib"

module HTTPX
  module Transcoder
    module GZIP
      class Deflater < Transcoder::Deflater
        def initialize(body)
          @compressed_chunk = "".b
          @deflater = nil
          super
        end

        def deflate(chunk)
          @deflater ||= Zlib::GzipWriter.new(self)

          if chunk.nil?
            unless @deflater.closed?
              @deflater.flush
              @deflater.close
              compressed_chunk
            end
          else
            @deflater.write(chunk)
            compressed_chunk
          end
        end

        private

        def write(*chunks)
          chunks.sum do |chunk|
            chunk = chunk.to_s
            @compressed_chunk << chunk
            chunk.bytesize
          end
        end

        def compressed_chunk
          @compressed_chunk.dup
        ensure
          @compressed_chunk.clear
        end
      end

      class Inflater
        # size of the compressed slices fed to zlib at a time when the output size is limited. The deflate
        # format can't expand data more than ~1032:1, which bounds the output of each slice.
        INPUT_SLICE_SIZE = 256

        def initialize(bytesize)
          @inflater = Zlib::Inflate.new(Zlib::MAX_WBITS + 32)
          @bytesize = bytesize
        end

        # inflates +chunk+. When +max_bytesize+ is given, +chunk+ is inflated in small slices, and it stops as soon as
        # the output exceeds it (the output returned will then be bigger than +max_bytesize+, and incomplete).
        def call(chunk, max_bytesize = Float::INFINITY)
          if max_bytesize == Float::INFINITY
            buffer = @inflater.inflate(chunk)
          else
            buffer = "".b
            offset = 0
            while offset < chunk.bytesize
              buffer << @inflater.inflate(chunk.byteslice(offset, INPUT_SLICE_SIZE))
              # no point in finishing a stream which was cut short
              return buffer if buffer.bytesize > max_bytesize

              offset += INPUT_SLICE_SIZE
            end
          end

          @bytesize -= chunk.bytesize
          if @bytesize <= 0
            buffer << @inflater.finish
            @inflater.close
          end
          buffer
        end
      end

      module_function

      def encode(body)
        Deflater.new(body)
      end

      def decode(response, bytesize: nil)
        bytesize ||= response.headers.key?("content-length") ? response.headers["content-length"].to_i : Float::INFINITY
        Inflater.new(bytesize)
      end
    end
  end
end
