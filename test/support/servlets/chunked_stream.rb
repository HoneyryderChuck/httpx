# frozen_string_literal: true

require_relative "test"

# responds to every request by sending each of +chunks+ as a separate write.
# It does chunked encoding for HTTP/1.1 .
# When +gate+ (a Thread::Queue) is passed, it waits for an item to be
# pushed to it before sending each chunk past the first.
class ChunkedStream < TestHTTP2Server
  attr_reader :requests_received

  def initialize(chunks:, gate: nil, **kwargs)
    super(**kwargs)
    @chunks = chunks
    @gate = gate
    @requests_received = 0
  end

  private

  def handle_connection(conn, sock)
    case sock
    when TCPSocket
      handle_http1_chunked_encoding(sock)
    else
      super
    end
  end

  def handle_http1_chunked_encoding(sock)
    sock.readpartial(2048) # enough to read headers
    @requests_received += 1
    sock.write "HTTP/1.1 200 OK\r\n" \
               "Connection: close\r\n" \
               "Content-Type: application/octet-stream\r\n" \
               "Transfer-Encoding: chunked\r\n\r\n"
    each_chunk do |chunk|
      sock.write "#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n"
      sock.flush
    end
    sock.write "0\r\n\r\n"
    sock.close
  rescue IOError, SystemCallError
    nil
  end

  def handle_request(_conn, stream)
    stream.on(:half_close) do
      @requests_received += 1
      stream.headers({ ":status" => "200", "content-type" => "application/octet-stream" }, end_stream: false)

      each_chunk { |chunk| stream.data(chunk, end_stream: false) }
      stream.data("", end_stream: true)
    end
  end

  def each_chunk
    @chunks.each_with_index do |chunk, idx|
      @gate.pop if @gate && idx.positive?
      yield chunk
    end
  end
end
