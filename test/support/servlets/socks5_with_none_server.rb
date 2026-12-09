# frozen_string_literal: true

require_relative "test"

class Sock5WithNoneServer < Socks5Server
  private

  def handle_socket(sock)
    # skip verification
    read_greeting(sock)

    write_method(sock, NO_ACCEPTABLE_METHODS)
  rescue IOError, SystemCallError
  ensure
    sock.close
  end
end
