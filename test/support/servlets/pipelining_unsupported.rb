# frozen_string_literal: true

# Read the first batch in full, send the scripted reply and close the socket.
# Subsequent connections answer each request normally.
class PipeliningUnsupportedServer
  RESPONSE = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nOK"

  attr_reader :paths

  def initialize(batch_size, reply = RESPONSE)
    @server = TCPServer.new("127.0.0.1", 0)
    @batch_size = batch_size
    @reply = reply
    @paths = []
  end

  def origin
    _, port, ip, _ = @server.addr
    "http://#{ip}:#{port}"
  end

  def start
    loop do
      sock = @server.accept
      begin
        handle(sock)
      rescue IOError, SystemCallError
        # client went away
      ensure
        sock.close
      end
    end
  rescue IOError, SystemCallError
    # server shut down
  end

  def shutdown
    @server.close
  end

  private

  def handle(sock)
    while (headers = sock.gets("\r\n\r\n"))
      sock.read(headers[/^Content-Length: (\d+)/i, 1].to_i)
      @paths << headers.split(" ", 3)[1]
      next if @paths.size < @batch_size

      if @paths.size == @batch_size
        sock.write(@reply)
        return
      end

      sock.write(RESPONSE)
    end
  end
end
