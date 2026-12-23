# frozen_string_literal: true

# TCP server which answers every request with the same canned response, and closes the connection afterwards.
class CannedResponseServer
  def initialize(host, response)
    @server = TCPServer.new(host, 0)
    @response = response
  end

  def port
    @server.addr[1]
  end

  def origin
    _, port, ip, _ = @server.addr
    "http://#{ip.include?(":") ? "[#{ip}]" : ip}:#{port}"
  end

  def start
    loop do
      sock = @server.accept
      begin
        sock.gets("\r\n\r\n")
        sock.write(@response)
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
end
