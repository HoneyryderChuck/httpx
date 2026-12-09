# frozen_string_literal: true

require_relative "test_helper"
require "httpx/plugins/proxy"

class ProxyTest < Minitest::Test
  include HTTPHelpers
  include HTTPX

  def test_parameters_equality
    params = parameters(username: "user", password: "pass")
    assert params == parameters(username: "user", password: "pass")
    assert params != parameters(username: "user2", password: "pass")
    assert params != parameters
    assert params == URI.parse("http://user:pass@proxy")
    assert params == "http://user:pass@proxy"
    assert params != "bamalam"
    assert params != 1
  end

  %w[basic digest ntlm].each do |auth_method|
    define_method :"test_proxy_factory_#{auth_method}" do
      basic_proxy_opts = HTTPX.plugin(:proxy).__send__(:"with_proxy_#{auth_method}_auth", username: "user",
                                                                                          password: "pass").instance_variable_get(:@options)
      proxy = basic_proxy_opts.proxy
      assert proxy.username == "user"
      assert proxy.password == "pass"
      assert proxy.scheme == auth_method
    end
  end

  def test_proxy_unsupported_scheme
    res = HTTPX.plugin(:proxy).with_proxy(uri: "https://proxy:123").get("http://smth.com")
    verify_error_response(res, HTTPX::ProxyError)
    verify_error_response(res, "https: unsupported proxy protocol")
  end

  def test_http_proxy_connect_tunnel_happy_eyeballs_ipv4_wins
    start_test_servlet(KeepAliveServer, tls: true) do |origin_server|
      start_test_servlet(ConnectProxyServer) do |proxy_server|
        start_test_servlet(IPv4OnlyDNSResolver) do |dns_server|
          proxy_uri = "http://proxy.httpx.test:#{proxy_server.origin.port}"
          session = HTTPX.plugin(SessionWithPool)
                         .plugin(:proxy)
                         .plugin(ProxyResponseDetector)
                         .with(
                           ip_families: [Socket::AF_INET6, Socket::AF_INET],
                           ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE },
                           resolver_class: :native,
                           resolver_options: { nameserver: [dns_server.nameserver], cache: false, search: [], timeouts: [3, 3] }
                         )
                         .with_proxy(uri: proxy_uri)

          session.wrap do |http|
            response = http.get("#{origin_server.origin}/")

            verify_status(response, 200)
            assert response.proxied?
            assert dns_server.aaaa_queries <= 1,
                   "expected IPv4 sibling to win before AAAA DNS retry (saw #{dns_server.aaaa_queries} AAAA queries)"
            assert proxy_server.connect_requests.size == 1

            conns = http.connections
            assert conns.size == 2
            assert(conns.one? { |c| c.family == Socket::AF_INET6 && c.main_sibling && c.state == :closed })
            assert(conns.one? { |c| c.family == Socket::AF_INET && !c.main_sibling })
            assert http.pool.connections.size <= 1
          end
        end
      end
    end
  end

  def test_http_proxy_plain_http_happy_eyeballs_ipv4_wins
    start_test_servlet(KeepAliveServer) do |origin_server|
      start_test_servlet(ConnectProxyServer) do |proxy_server|
        start_test_servlet(IPv4OnlyDNSResolver) do |dns_server|
          proxy_uri = "http://proxy.httpx.test:#{proxy_server.origin.port}"
          session = HTTPX.plugin(SessionWithPool)
                         .plugin(:proxy)
                         .plugin(ProxyResponseDetector)
                         .with(
                           ip_families: [Socket::AF_INET6, Socket::AF_INET],
                           resolver_class: :native,
                           resolver_options: { nameserver: [dns_server.nameserver], cache: false, search: [], timeouts: [3, 3] }
                         )
                         .with_proxy(uri: proxy_uri)

          session.wrap do |http|
            response = http.get("#{origin_server.origin}/")

            verify_status(response, 200)
            assert response.proxied?
            assert dns_server.aaaa_queries <= 1,
                   "expected IPv4 sibling to win before AAAA DNS retry (saw #{dns_server.aaaa_queries} AAAA queries)"
            assert proxy_server.connect_requests.empty?

            conns = http.connections
            assert conns.size == 2
            assert(conns.one? { |c| c.family == Socket::AF_INET6 && c.main_sibling && c.state == :closed })
            assert(conns.one? { |c| c.family == Socket::AF_INET && !c.main_sibling })
          end
        end
      end
    end
  end

  def test_socks4_proxy_happy_eyeballs_ipv4_wins
    start_test_servlet(KeepAliveServer) do |origin_server|
      start_test_servlet(Socks4TunnelServer) do |proxy_server|
        start_test_servlet(IPv4OnlyDNSResolver) do |dns_server|
          proxy_uri = "socks4://proxy.httpx.test:#{proxy_server.port}"
          session = HTTPX.plugin(SessionWithPool)
                         .plugin(:proxy)
                         .plugin(ProxyResponseDetector)
                         .with(
                           ip_families: [Socket::AF_INET6, Socket::AF_INET],
                           timeout: { connect_timeout: 5 },
                           resolver_class: :native,
                           resolver_options: { nameserver: [dns_server.nameserver], cache: false, search: [], timeouts: [3, 3] }
                         )
                         .with_proxy(uri: proxy_uri)

          session.wrap do |http|
            response = http.get("#{origin_server.origin}/")

            verify_status(response, 200)
            assert response.proxied?
            assert dns_server.aaaa_queries <= 1,
                   "expected IPv4 sibling to win before AAAA DNS retry (saw #{dns_server.aaaa_queries} AAAA queries)"

            conns = http.connections
            assert conns.size == 2
            assert(conns.one? { |c| c.family == Socket::AF_INET6 && c.main_sibling && c.state == :closed })
            assert(conns.one? { |c| c.family == Socket::AF_INET && !c.main_sibling })
          end
        end
      end
    end
  end

  def test_socks4a_proxy_happy_eyeballs_ipv4_wins
    start_test_servlet(KeepAliveServer, tls: true) do |origin_server|
      start_test_servlet(Socks4TunnelServer) do |proxy_server|
        start_test_servlet(IPv4OnlyDNSResolver) do |dns_server|
          proxy_uri = "socks4a://proxy.httpx.test:#{proxy_server.port}"
          session = HTTPX.plugin(SessionWithPool)
                         .plugin(:proxy)
                         .plugin(ProxyResponseDetector)
                         .with(
                           ip_families: [Socket::AF_INET6, Socket::AF_INET],
                           ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE },
                           timeout: { connect_timeout: 5 },
                           resolver_class: :native,
                           resolver_options: { nameserver: [dns_server.nameserver], cache: false, search: [], timeouts: [3, 3] }
                         )
                         .with_proxy(uri: proxy_uri)

          session.wrap do |http|
            response = http.get("#{origin_server.origin}/")

            verify_status(response, 200)
            assert response.proxied?
            assert dns_server.aaaa_queries <= 1,
                   "expected IPv4 sibling to win before AAAA DNS retry (saw #{dns_server.aaaa_queries} AAAA queries)"

            conns = http.connections
            assert conns.size == 2
            assert(conns.one? { |c| c.family == Socket::AF_INET6 && c.main_sibling && c.state == :closed })
            assert(conns.one? { |c| c.family == Socket::AF_INET && !c.main_sibling })
          end
        end
      end
    end
  end

  def test_socks5_proxy_happy_eyeballs_ipv4_wins
    start_test_servlet(KeepAliveServer, tls: true) do |origin_server|
      start_test_servlet(Socks5TunnelServer) do |proxy_server|
        start_test_servlet(IPv4OnlyDNSResolver) do |dns_server|
          proxy_uri = "socks5://proxy.httpx.test:#{proxy_server.port}"
          session = HTTPX.plugin(SessionWithPool)
                         .plugin(:proxy)
                         .plugin(ProxyResponseDetector)
                         .with(
                           ip_families: [Socket::AF_INET6, Socket::AF_INET],
                           ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE },
                           timeout: { connect_timeout: 5 },
                           resolver_class: :native,
                           resolver_options: { nameserver: [dns_server.nameserver], cache: false, search: [], timeouts: [3, 3] }
                         )
                         .with_proxy(uri: proxy_uri)

          session.wrap do |http|
            response = http.get("#{origin_server.origin}/")

            verify_status(response, 200)
            assert response.proxied?
            assert dns_server.aaaa_queries <= 1,
                   "expected IPv4 sibling to win before AAAA DNS retry (saw #{dns_server.aaaa_queries} AAAA queries)"

            conns = http.connections
            assert conns.size == 2
            assert(conns.one? { |c| c.family == Socket::AF_INET6 && c.main_sibling && c.state == :closed })
            assert(conns.one? { |c| c.family == Socket::AF_INET && !c.main_sibling })
          end
        end
      end
    end
  end

  def test_proxy_happy_eyeballs_main_sibling_wins_closes_cloned_sibling
    %w[http socks4 socks5].each do |scheme|
      server_class = case scheme
                     when "http" then ConnectProxyServer
                     when "socks4" then Socks4TunnelServer
                     when "socks5" then Socks5TunnelServer
      end

      start_test_servlet(server_class) do |proxy_server|
        port = proxy_server.respond_to?(:port) ? proxy_server.port : proxy_server.origin.port
        session = HTTPX.plugin(SessionWithPool)
                       .plugin(:proxy)
                       .with_proxy(uri: "#{scheme}://127.0.0.1:#{port}")
        selector = Selector.new
        options = session.instance_variable_get(:@options)
        uri = URI("https://example.com/")
        req = session.build_request("GET", uri, {}, options)

        main_conn = options.connection_class.new(uri, options)
        main_conn.family = Socket::AF_INET6
        main_conn.addresses = [Resolver::Entry.new("127.0.0.1")]
        session.select_connection(main_conn, selector)
        main_conn.send(req)

        cloned_conn = options.connection_class.new(uri, options)
        cloned_conn.family = Socket::AF_INET
        cloned_conn.addresses = [Resolver::Entry.new("127.0.0.1")]
        main_conn.sibling = cloned_conn
        session.select_connection(cloned_conn, selector)

        connect_until_connected(main_conn)

        assert main_conn.state == :connecting, "expected #{scheme} main sibling to be :connecting, was #{main_conn.state}"
        assert cloned_conn.state == :closed, "expected #{scheme} cloned sibling to be closed, was #{cloned_conn.state}"
        assert main_conn.sibling.nil?
        assert session.pool.connections.empty?, "cloned sibling should not be checked into pool"

        main_conn.force_close(true)
      end
    end
  end

  def test_proxy_connecting_when_sibling_already_closed_without_pending
    %w[http socks4 socks5].each do |scheme|
      server_class = case scheme
                     when "http" then ConnectProxyServer
                     when "socks4" then Socks4TunnelServer
                     when "socks5" then Socks5TunnelServer
      end

      start_test_servlet(server_class) do |proxy_server|
        port = proxy_server.respond_to?(:port) ? proxy_server.port : proxy_server.origin.port
        session = HTTPX.plugin(SessionWithPool)
                       .plugin(:proxy)
                       .with_proxy(uri: "#{scheme}://127.0.0.1:#{port}")
        selector = Selector.new
        options = session.instance_variable_get(:@options)
        uri = URI("https://example.com/")

        main_conn = options.connection_class.new(uri, options)
        main_conn.family = Socket::AF_INET6
        session.select_connection(main_conn, selector)

        cloned_conn = options.connection_class.new(uri, options)
        cloned_conn.family = Socket::AF_INET
        cloned_conn.addresses = [Resolver::Entry.new("127.0.0.1")]
        main_conn.sibling = cloned_conn
        session.select_connection(cloned_conn, selector)

        # simulate main sibling failing via on_error -> reset (checking itself into pool, draining pending)
        main_conn.reset
        assert main_conn.state == :closed
        pool_size_before = session.pool.connections.size

        connect_until_connected(cloned_conn)

        assert cloned_conn.state == :closed,
               "expected #{scheme} cloned sibling with empty pending to close, was #{cloned_conn.state}"
        assert session.pool.connections.size == pool_size_before,
               "expected #{scheme} cloned sibling not to leak into pool"
      end
    end
  end

  def test_proxy_connecting_when_sibling_already_connected
    %w[http socks4 socks5].each do |scheme|
      server_class = case scheme
                     when "http" then ConnectProxyServer
                     when "socks4" then Socks4TunnelServer
                     when "socks5" then Socks5TunnelServer
      end

      start_test_servlet(server_class) do |proxy_server|
        port = proxy_server.respond_to?(:port) ? proxy_server.port : proxy_server.origin.port
        session = HTTPX.plugin(SessionWithPool)
                       .plugin(:proxy)
                       .with_proxy(uri: "#{scheme}://127.0.0.1:#{port}")
        selector = Selector.new
        options = session.instance_variable_get(:@options)
        uri = URI("https://example.com/")
        req = session.build_request("GET", uri, {}, options)

        main_conn = options.connection_class.new(uri, options)
        main_conn.family = Socket::AF_INET6
        main_conn.addresses = [Resolver::Entry.new("127.0.0.1")]
        session.select_connection(main_conn, selector)
        main_conn.send(req)

        # establish TCP on main sibling before wiring sibling relation to simulate race
        tcp_connect_until_connected(main_conn)

        cloned_conn = options.connection_class.new(uri, options)
        cloned_conn.family = Socket::AF_INET
        cloned_conn.addresses = [Resolver::Entry.new("127.0.0.1")]
        main_conn.sibling = cloned_conn
        session.select_connection(cloned_conn, selector)

        connect_until_connected(cloned_conn)

        assert cloned_conn.state == :closed,
               "expected #{scheme} losing sibling to close, was #{cloned_conn.state}"
        assert main_conn.state != :closed,
               "expected #{scheme} already-connected sibling to stay open"
        assert main_conn.pending == [req]
        assert session.pool.connections.empty?,
               "expected #{scheme} losing sibling not to leak into pool"

        main_conn.force_close(true)
      end
    end
  end

  def test_proxy_connecting_when_cloned_sibling_already_connected
    start_test_servlet(ConnectProxyServer) do |proxy_server|
      session = HTTPX.plugin(SessionWithPool)
                     .plugin(:proxy)
                     .with_proxy(uri: proxy_server.origin)
      selector = Selector.new
      options = session.instance_variable_get(:@options)
      uri = URI("https://example.com/")
      req = session.build_request("GET", uri, {}, options)

      main_conn = options.connection_class.new(uri, options)
      main_conn.family = Socket::AF_INET6
      main_conn.addresses = [Resolver::Entry.new("127.0.0.1")]
      session.select_connection(main_conn, selector)
      main_conn.send(req)

      cloned_conn = options.connection_class.new(uri, options)
      cloned_conn.family = Socket::AF_INET
      cloned_conn.addresses = [Resolver::Entry.new("127.0.0.1")]
      session.select_connection(cloned_conn, selector)
      tcp_connect_until_connected(cloned_conn)

      main_conn.sibling = cloned_conn

      connect_until_connected(main_conn)

      assert main_conn.state == :closed
      assert cloned_conn.state != :closed
      assert cloned_conn.pending == [req]
      assert session.pool.connections.empty?

      cloned_conn.force_close(true)
    end
  end

  def test_proxy_connecting_with_empty_pending_resets_cleanly
    %w[http socks4 socks5].each do |scheme|
      server_class = case scheme
                     when "http" then ConnectProxyServer
                     when "socks4" then Socks4TunnelServer
                     when "socks5" then Socks5TunnelServer
      end

      start_test_servlet(server_class) do |proxy_server|
        port = proxy_server.respond_to?(:port) ? proxy_server.port : proxy_server.origin.port
        session = HTTPX.plugin(SessionWithPool)
                       .plugin(:proxy)
                       .with_proxy(uri: "#{scheme}://127.0.0.1:#{port}")
        selector = Selector.new
        options = session.instance_variable_get(:@options)
        uri = URI("https://example.com/")

        conn = options.connection_class.new(uri, options)
        conn.addresses = [Resolver::Entry.new("127.0.0.1")]
        session.select_connection(conn, selector)

        connect_until_connected(conn)

        assert conn.state == :closed,
               "expected #{scheme} proxy connection without pending requests to close, was #{conn.state}"
      end
    end
  end

  def test_proxy_handshake_completion_with_empty_pending_resets_cleanly
    # HTTP CONNECT 200 with empty @pending
    session = HTTPX.plugin(SessionWithPool).plugin(:proxy).with_proxy(uri: "http://127.0.0.1:3128")
    options = session.instance_variable_get(:@options)
    uri = URI("https://example.com/")
    http_conn = options.connection_class.new(uri, options)
    http_conn.instance_variable_set(:@state, :connecting)
    connect_req = options.connect_request_class.new(uri, options)
    ok_response = options.response_class.new(connect_req, 200, "1.1", {})

    catch(:called) { http_conn.__send__(:__http_on_connect, connect_req, ok_response) }
    assert http_conn.state == :closed

    # SOCKS4 GRANTED with empty @pending
    socks4_session = HTTPX.plugin(SessionWithPool).plugin(:proxy).with_proxy(uri: "socks4://127.0.0.1:1080")
    socks4_options = socks4_session.instance_variable_get(:@options)
    socks4_conn = socks4_options.connection_class.new(uri, socks4_options)
    socks4_conn.instance_variable_set(:@state, :connecting)

    catch(:called) { socks4_conn.__send__(:__socks4_on_packet, [0, 0x5A, 0, 0].pack("CCnN")) }
    assert socks4_conn.state == :closed

    # SOCKS5 :negotiating transition with empty @pending
    socks5_session = HTTPX.plugin(SessionWithPool).plugin(:proxy).with_proxy(uri: "socks5://127.0.0.1:1080")
    socks5_options = socks5_session.instance_variable_get(:@options)
    socks5_conn = socks5_options.connection_class.new(uri, socks5_options)
    socks5_conn.instance_variable_set(:@state, :connecting)

    socks5_conn.__send__(:transition, :negotiating)
    assert socks5_conn.state == :closed

    # SOCKS5 SUCCESS packet with empty @pending
    socks5_conn2 = socks5_options.connection_class.new(uri, socks5_options)
    socks5_conn2.instance_variable_set(:@state, :negotiating)

    catch(:called) { socks5_conn2.__send__(:__socks5_on_packet, [5, 0, 0, 1, 0, 0, 0, 0, 0].pack("CCCCCCCCn")) }
    assert socks5_conn2.state == :closed
  end

  private

  def connect_until_connected(conn)
    50.times do
      conn.__send__(:try_connect)
      break unless conn.state == :idle

      conn.to_io.wait_writable(0.1)
    end
  end

  def tcp_connect_until_connected(conn)
    50.times do
      conn.io.connect
      break if conn.io.connected?

      conn.to_io.wait_writable(0.1)
    end
  end

  def parameters(uri: "http://proxy", **args)
    Plugins::Proxy::Parameters.new(uri: uri, **args)
  end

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
      if extract_family(query) == 28 # withhold AAAA so IPv4 sibling wins Happy Eyeballs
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

  class Socks4TunnelServer
    attr_reader :port

    def initialize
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

  class Socks5TunnelServer
    attr_reader :port

    def initialize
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
      greeting = client.read(2)
      return unless greeting && greeting.bytesize == 2

      ver, nmethods = greeting.unpack("CC")
      return unless ver == 5

      client.read(nmethods)
      client.write([5, 0].pack("CC"))

      req_hdr = client.read(4)
      return unless req_hdr && req_hdr.bytesize == 4

      ver, cmd, _rsv, atyp = req_hdr.unpack("CCCC")
      return unless ver == 5 && cmd == 1

      host = case atyp
             when 1
               IPAddr.new_ntoh(client.read(4)).to_s
             when 3
               len = client.read(1).unpack1("C")
               client.read(len)
             when 4
               IPAddr.new_ntoh(client.read(16)).to_s
             else
               return
      end
      port = client.read(2).unpack1("n")

      upstream = TCPSocket.new(host, port)
      client.write([5, 0, 0, 1, 127, 0, 0, 1, 0].pack("CCCCCCCCn"))
      relay(client, upstream)
    rescue IOError, SystemCallError
    ensure
      upstream&.close
      client&.close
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
end
