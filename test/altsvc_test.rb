# frozen_string_literal: true

require_relative "test_helper"

class AltSvcTest < Minitest::Test
  include HTTPX

  def setup
    @servers = []
    @acceptors = []
  end

  def teardown
    @servers.each(&:close)
    @acceptors.each do |acceptor|
      acceptor.join(1) || acceptor.kill
    end
  end

  def test_altsvc_cache
    assert AltSvc.cached_altsvc("http://www.example-altsvc-cache.com").empty?
    AltSvc.cached_altsvc_set("http://www.example-altsvc-cache.com", { "origin" => "http://alt.example-altsvc-cache.com", "ma" => 2 })
    entries = AltSvc.cached_altsvc("http://www.example-altsvc-cache.com")
    assert !entries.empty?
    entry = entries.first
    assert entry["origin"] == "http://alt.example-altsvc-cache.com"
    sleep 3
    assert AltSvc.cached_altsvc("http://www.example-altsvc-cache.com").empty?
  end

  def test_altsvc_scheme
    assert_equal "https", AltSvc.parse_altsvc_scheme("h2")
    assert_equal "http", AltSvc.parse_altsvc_scheme("h2c")
    assert AltSvc.parse_altsvc_scheme("wat").nil?
  end

  def test_altsvc_parse_svc
    assert_equal [[URI("https://alt.example.com"), { "proto" => "h2" }]], AltSvc.parse("h2=\"alt.example.com\"").to_a
  end

  def test_altsvc_parse_multiple_svc
    assert_equal [[URI("https://alt.example.com"), { "proto" => "h2" }], [URI("https://alt2.example.com"), { "proto" => "h2" }]],
                 AltSvc.parse("h2=\"alt.example.com\", h2=\"alt2.example.com\"").to_a
  end

  def test_altsvc_parse_svc_with_port
    assert_equal [[URI("https://alt.example.com:8000"), { "proto" => "h2" }]], AltSvc.parse("h2=\"alt.example.com:8000\"").to_a
  end

  def test_altsvc_parse_multiple_svc_with_port
    assert_equal [[URI("https://alt.example.com:8000"), { "proto" => "h2" }], [URI("https://alt2.example.com:8000"), { "proto" => "h2" }]],
                 AltSvc.parse("h2=\"alt.example.com:8000\", h2=\"alt2.example.com:8000\"").to_a
  end

  def test_altsvc_parse_svcs
    assert_equal [[URI("https://alt.example.com:8000"), { "proto" => "h2" }], [URI("https://alt3.example.com"), { "proto" => "h2" }]],
                 AltSvc.parse("h2=\"alt.example.com:8000\", h2=\":443\"", host: "alt3.example.com").to_a
  end

  def test_altsvc_parse_svc_prop
    assert_equal [[URI("https://alt.example.com:8000"), { "ma" => "60", "proto" => "h2" }]],
                 AltSvc.parse("h2=\"alt.example.com:8000\"; ma=60").to_a
  end

  def test_altsvc_parse_multiple_svc_prop
    assert_equal [[URI("https://alt.example.com"), { "ma" => "60", "proto" => "h2" }],
                  [URI("https://alt2.example.com"), { "proto" => "h2", "ma" => "60" }]],
                 AltSvc.parse("h2=\"alt.example.com\", h2=\"alt2.example.com\"; ma=60").to_a
  end

  def test_altsvc_parse_svc_props
    assert_equal [[URI("https://alt.example.com:8000"), { "ma" => "60", "persist" => "1", "proto" => "h2" }]],
                 AltSvc.parse("h2=\"alt.example.com:8000\"; ma=60; persist=1").to_a
  end

  def test_altsvc_parse_svc_with_versions
    assert_equal [[URI("https://alt3.example.com"), { "ma" => "2592000", "v" => "\"46,43,39\"", "proto" => "quic" }]],
                 AltSvc.parse("quic=\":443\"; ma=2592000; v=\"46,43,39\"", host: "alt3.example.com").to_a
  end

  def test_altsvc_parse_svcs_with_props
    assert_equal [[URI("https://alt3.example.com"), { "ma" => "2592000", "v" => "\"46,43\"", "proto" => "quic" }],
                  [URI("https://alt3.example.com"), { "ma" => "2592000", "proto" => "h3-Q046" }],
                  [URI("https://alt3.example.com"), { "ma" => "2592000", "proto" => "h3-Q043" }]],
                 AltSvc.parse("quic=\":443\"; ma=2592000; v=\"46,43\",h3-Q046=\":443\"; ma=2592000,h3-Q043=\":443\"; ma=2592000",
                              host: "alt3.example.com").to_a
  end

  def test_altsvc_clear_cache
    AltSvc.cached_altsvc_set("http://www.example-clear-cache.com", { "origin" => "http://alt.example-clear-cache.com", "ma" => 2 })
    entries = AltSvc.cached_altsvc("http://www.example-clear-cache.com")
    assert !entries.empty?

    req = Request.new("GET", "http://www.example-clear-cache.com/", Options.new)
    res = Response.new(req, 200, "2.0", { "alt-svc" => "clear" })

    AltSvc.emit(req, res) {}

    entries = AltSvc.cached_altsvc("http://www.example-clear-cache.com")
    assert entries.empty?
  end

  # with the system resolver, the connection to the advertised alternative service has to be resolved
  # by a resolver which already answered (and closed after) the connection to the origin.
  {
    dual_stack: [Socket::AF_INET6, Socket::AF_INET], # one of the families has no answer for 127.0.0.1
    ipv4_only: [Socket::AF_INET],
  }.each do |name, ip_families|
    define_method :"test_altsvc_connection_system_resolver_#{name}" do
      alt_server = start_altsvc_server { "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nalt" }
      origin_server = start_altsvc_server do
        "HTTP/1.1 301 Moved Permanently\r\nLocation: /en/\r\nAlt-Svc: h2c=\":#{alt_server.addr[1]}\"\r\n" \
          "Content-Length: 0\r\nConnection: close\r\n\r\n"
      end

      response = HTTPX.plugin(:follow_redirects)
                      .with(resolver_class: :system, resolver_options: { cache: false },
                            ip_families: ip_families, timeout: { request_timeout: 2 })
                      .get("http://127.0.0.1:#{origin_server.addr[1]}/")

      raise response.error if response.is_a?(HTTPX::ErrorResponse)

      assert_equal 200, response.status
      assert_equal "alt", response.body.to_s
    end
  end

  private

  # loopback http/1.1 server which answers every request with the response returned by the block.
  def start_altsvc_server(&response)
    server = TCPServer.new("127.0.0.1", 0)
    @servers << server
    @acceptors << Thread.start do
      loop do
        Thread.start(server.accept) do |sock|
          nil while (line = sock.gets) && line != "\r\n"
          sock.write(response.call)
        rescue SystemCallError, IOError
          nil
        ensure
          sock.close
        end
      end
    rescue IOError
      nil
    end
    server
  end
end
