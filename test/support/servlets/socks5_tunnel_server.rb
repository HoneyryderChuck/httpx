# frozen_string_literal: true

require_relative "test"

class Socks5TunnelServer < Socks5Server
  CONNECT = 1

  ATYP_IPV4 = 1
  ATYP_DOMAIN = 3
  ATYP_IPV6 = 4

  def initialize(reply_delay: nil)
    super()
    @reply_delay = reply_delay
  end

  private

  def handle_socket(sock)
    return sock.close unless read_greeting(sock)

    write_method(sock, NO_AUTH)

    host, port = read_connect_request(sock)
    return sock.close unless host

    upstream = TCPSocket.new(host, port)
    sleep(@reply_delay) if @reply_delay
    sock.write([VERSION, 0, 0, ATYP_IPV4, 127, 0, 0, 1, 0].pack("CCCCCCCCn"))
    tunnel(sock, upstream)
  rescue IOError, SystemCallError
    upstream&.close
    sock.close unless sock.closed?
  end

  def read_connect_request(sock)
    req_hdr = sock.read(4)
    return unless req_hdr && req_hdr.bytesize == 4

    version, cmd, _rsv, atyp = req_hdr.unpack("CCCC")
    return unless version == VERSION && cmd == CONNECT

    host =
      case atyp
      when ATYP_IPV4
        IPAddr.new_ntoh(sock.read(4)).to_s
      when ATYP_DOMAIN
        len = sock.read(1).unpack1("C")
        sock.read(len)
      when ATYP_IPV6
        IPAddr.new_ntoh(sock.read(16)).to_s
      else
        return
      end
    port = sock.read(2).unpack1("n")

    [host, port]
  end
end
