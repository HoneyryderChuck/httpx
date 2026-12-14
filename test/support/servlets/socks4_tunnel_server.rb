# frozen_string_literal: true

class Socks4TunnelServer
  attr_reader :port

  def initialize(reply_delay: nil)
    @reply_delay = reply_delay
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @threads = []
  end

  def shutdown
    @server.close
    @threads.each { |th| th.kill if th.alive? }
  end

  def start
    loop do
      client = @server.accept
      @threads << Thread.new(client) { |sock| handle_client(sock) }
    end
  rescue IOError
  end

  private

  def handle_client(client)
    header = client.read(8)
    return unless header && header.bytesize == 8

    ver, cmd, port, *ip_bytes = header.unpack("CCnC4")
    return unless ver == 4 && cmd == 1

    read_nul_string(client) # userid
    host = if ip_bytes[0, 3] == [0, 0, 0] && ip_bytes[3] != 0
      read_nul_string(client) # SOCKS4a domain
    else
      ip_bytes.join(".")
    end

    upstream = TCPSocket.new(host, port)
    sleep(@reply_delay) if @reply_delay
    client.write([0, 0x5A, port, 0].pack("CCnN"))
    relay(client, upstream)
  rescue IOError, SystemCallError
  ensure
    upstream&.close
    client&.close
  end

  def read_nul_string(io)
    str = +""
    while (ch = io.read(1)) && ch != "\x00"
      str << ch
    end
    str
  end

  def relay(a, b)
    t = Thread.new do
      IO.copy_stream(a, b)
    rescue IOError, SystemCallError
    end
    begin
      IO.copy_stream(b, a)
    rescue IOError, SystemCallError
    end
    t.join(1)
  end
end
