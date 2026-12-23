# frozen_string_literal: true

require_relative "test_helper"
require "httpx/plugins/proxy"

class ProxyTest < Minitest::Test
  include HTTPHelpers
  include ProxyHelper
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

  def test_parameters_equality_connection_settings
    params = parameters(username: "user", password: "pass", ssl: { verify_mode: OpenSSL::SSL::VERIFY_PEER })
    assert params == parameters(username: "user", password: "pass", ssl: { verify_mode: OpenSSL::SSL::VERIFY_PEER })
    assert params != parameters(username: "user", password: "pass", ssl: { verify_mode: OpenSSL::SSL::VERIFY_NONE })
    assert params != parameters(username: "user", password: "pass", ssl: { verify_mode: OpenSSL::SSL::VERIFY_PEER }, protocol: "h2")
    assert params != parameters(username: "user", password: "pass", ssl: { verify_mode: OpenSSL::SSL::VERIFY_PEER },
                                no_proxy: %w[localhost])

    fallback = parameters(uri: %w[http://proxy http://proxy2])
    assert fallback == parameters(uri: %w[http://proxy http://proxy2])
    assert fallback != parameters(uri: %w[http://proxy http://proxy3])
    assert fallback != parameters
  end

  def test_parameters_equality_reuses_connection_for_equal_proxy_options
    opts_class = HTTPX.plugin(:proxy).class.default_options.class
    proxy = { uri: "http://user:pass@proxy" }

    assert opts_class.new(proxy: proxy).connection_options_match?(opts_class.new(proxy: proxy.dup))
    assert !opts_class.new(proxy: proxy).connection_options_match?(opts_class.new(proxy: proxy.merge(protocol: "h2")))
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
    res = HTTPX.plugin(:proxy).with_proxy(uri: "smth://proxy:123").get("http://smth.com")
    verify_error_response(res, HTTPX::ProxyError)
    verify_error_response(res, "smth: unsupported proxy protocol")
  end

  def test_proxy_connecting_when_sibling_already_closed_without_pending
    %w[http socks4 socks5].each do |scheme|
      server_class = case scheme
                     when "http" then ConnectProxyServer
                     when "socks4" then Socks4TunnelServer
                     when "socks5" then Socks5TunnelServer
      end

      start_test_servlet(server_class) do |proxy_server|
        session = HTTPX.plugin(SessionWithPool)
                       .plugin(:proxy)
                       .with_proxy(uri: "#{scheme}://127.0.0.1:#{proxy_server.port}")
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
        session = HTTPX.plugin(SessionWithPool)
                       .plugin(:proxy)
                       .with_proxy(uri: "#{scheme}://127.0.0.1:#{proxy_server.port}")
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

  def parameters(uri: "http://proxy", **args)
    Plugins::Proxy::Parameters.new(uri: uri, **args)
  end
end
