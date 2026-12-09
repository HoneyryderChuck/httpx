# frozen_string_literal: true

class IPv4OnlyDNSResolver < TestDNSResolver
  attr_reader :aaaa_queries

  def initialize
    @socket = UDPSocket.new(Socket::AF_INET)
    @socket.do_not_reverse_lookup = true
    @socket.bind("127.0.0.1", 0)
    @aaaa_queries = 0
    super(@socket.addr[1])
  end

  def start
    loop do
      query, (_, port, _, host) = @socket.recvfrom(4096)
      @queries += 1
      answer = dns_response(query)
      next unless answer

      @socket.send(answer, 0, host, port)
      @answers += 1
    end
  rescue IOError, SystemCallError
  end

  def shutdown
    @socket.close unless @socket.closed?
  end

  private

  def dns_response(query)
    if extract_family(query) == 28
      # withhold AAAA so IPv4 sibling wins Happy Eyeballs
      @aaaa_queries += 1
      return
    end

    super
  end

  def resolve(_domain, typevalue)
    return [IPAddr.new("127.0.0.1")] if typevalue == 1

    []
  end
end
