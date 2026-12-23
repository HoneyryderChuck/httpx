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

        # Zlib::Inflate#inflate only accepts the :buffer keyword since zlib 2.0.0 (ruby 3.0).
        INFLATE_BUFFER_KEYWORD = Gem::Version.new(Zlib::VERSION) >= Gem::Version.new("2.0.0")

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
            slice_buffer = INFLATE_BUFFER_KEYWORD ? "".b : nil
            offset = 0
            while offset < chunk.bytesize
              slice = chunk.byteslice(offset, INPUT_SLICE_SIZE)
              # +buffer:+ replaces the contents of the given string, so it's reused for every slice.
              buffer << (slice_buffer ? @inflater.inflate(slice, buffer: slice_buffer) : @inflater.inflate(slice))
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
