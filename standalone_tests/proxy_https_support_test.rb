# frozen_string_literal: true

require "test_helper"
require "httpx/plugins/proxy"

class ProxyHTTPSSupportTest < Minitest::Test
  include HTTPHelpers

  def test_proxy_https_supported
    with_io_like_supported(true) do
      session = HTTPX.plugin(:proxy)
      assert session.class.default_options.supported_proxy_protocols.include?("https")
    end
  end

  def test_proxy_https_unsupported
    with_io_like_supported(false) do
      session = HTTPX.plugin(:proxy)
      assert !session.class.default_options.supported_proxy_protocols.include?("https")

      res = session.with_proxy(uri: "https://proxy:443").get("https://smth.com")
      verify_error_response(res, HTTPX::ProxyError)
      verify_error_response(res, "https: unsupported proxy protocol")

      error = assert_raises(HTTPX::Error) { HTTPX.plugin(:"proxy/https") }
      assert error.message.start_with?("HTTPS proxies require openssl gem version ")

      error = assert_raises(HTTPX::Error) { HTTPX.plugin(:h2_proxy) }
      assert error.message.start_with?("the h2_proxy plugin requires openssl gem version ")
    end
  end

  private

  def with_io_like_supported(supported)
    original = HTTPX::SSL::IO_LIKE_SUPPORTED
    HTTPX::SSL.send(:remove_const, :IO_LIKE_SUPPORTED)
    HTTPX::SSL.const_set(:IO_LIKE_SUPPORTED, supported)
    yield
  ensure
    HTTPX::SSL.send(:remove_const, :IO_LIKE_SUPPORTED)
    HTTPX::SSL.const_set(:IO_LIKE_SUPPORTED, original)
  end
end
