# frozen_string_literal: true

require "uri"
require "net/http"
require "oga"

module ProxyHelper
  private

  def socks4_proxy
    Array(ENV["HTTPX_SOCKS4_PROXY"] || begin
      socks_proxies_list.select { |_, _, version, _, https| version == "SOCKS4" && https }
                        .map { |ip, port, _, _, _| "socks4://#{ip}:#{port}" }
    end)
  end

  def socks4a_proxy
    Array(ENV["HTTPX_SOCKS4A_PROXY"] || begin
      socks_proxies_list.select { |_, _, version, _, https| version == "SOCKS4" && https }
                        .map { |ip, port, _, _, _| "socks4a://#{ip}:#{port}" }
    end)
  end

  def socks5_proxy
    Array(ENV["HTTPX_SOCKS5_PROXY"] || begin
      socks_proxies_list.select { |_, _, version, _, https| version == "SOCKS5" && https }
                        .map { |ip, port, _, _, _| "socks5://#{ip}:#{port}" }
    end)
  end

  def http_proxy
    Array(ENV["HTTPX_HTTP_PROXY"] || begin
      http_proxies_list.map do |ip, port, _, _|
        "http://#{ip}:#{port}"
      end
    end)
  end

  def http2_proxy
    Array(ENV["HTTPX_HTTP2_PROXY"])
  end

  def https_proxy
    Array(ENV["HTTPX_HTTPS_PROXY"] || begin
      http_proxies_list.select { |_, _, https| https }.map do |ip, port, _|
        "http://#{ip}:#{port}"
      end
    end)
  end

  def ssh_proxy
    Array(ENV["HTTPX_SSH_PROXY"] || begin
      http_proxies_list.select { |_, _, https| https }.map do |ip, port, _|
        "ssh://#{ip}:#{port}"
      end
    end)
  end

  def http_proxies_list
    proxies_list(parse_http_proxies)
      .map do |line|
        ip_port, _, _, _, anonymous, https, _ = line.css("td").map(&:text)
        ip, port = ip_port&.split(":", 2)
        [ip, port, anonymous == "Anonymous", https == "Yes"]
      end.select { |ip, port, anonymous, _| ip && port && anonymous } # rubocop:disable Style/MultilineBlockChain
  end

  def socks_proxies_list
    proxies_list(parse_socks_proxies)
      .map do |line|
        ip_port, _, _, version, anonymous, https, _ = line.css("td").map(&:text)
        ip, port = ip_port&.split(":", 2)
        [ip, port, version, anonymous == "Anonymous", https == "Yes"]
      end.select { |ip, port, _, _anon, _| ip && port } # rubocop:disable Style/MultilineBlockChain
  end

  def proxies_list(document)
    row = document.enum_for(:each_node).find do |node|
      next unless node.is_a?(Oga::XML::Element)

      id = node.attribute("id")
      next unless id

      id.value == "list"
    end
    row ? row.css("tr") : []
  end

  def parse_http_proxies
    @parse_http_proxies ||= Oga.parse_html(fetch_http_proxies)
  end

  def fetch_http_proxies
    Net::HTTP.get_response(URI("https://free-proxy-list.net/ssl-proxy.html")).body
  end

  def parse_socks_proxies
    @parse_socks_proxies ||= Oga.parse_html(fetch_socks_proxies)
  end

  def fetch_socks_proxies
    Net::HTTP.get_response(URI("https://free-proxy-list.net/socks-proxy.html")).body
  end

  # drives +conn+ through connection establishment (including the proxy handshake).
  def connect_until_connected(conn)
    50.times do
      conn.__send__(:try_connect)
      break unless conn.state == :idle

      conn.to_io.wait_writable(0.1)
    end
  end

  # only establishes the TCP connection of +conn+.
  def tcp_connect_until_connected(conn)
    50.times do
      conn.io.connect
      break if conn.io.connected?

      conn.to_io.wait_writable(0.1)
    end
  end
end
