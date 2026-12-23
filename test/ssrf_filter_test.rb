# frozen_string_literal: true

require_relative "test_helper"

class HTTPXSsrfFilterTest < Minitest::Test
  include HTTPX
  include ResponseHelpers

  def test_plugin_ssrf_filter_nat64_embedded_public_ipv4_allowed
    assert !unsafe?("64:ff9b::808:808"), "8.8.8.8 behind NAT64 should be allowed"
    assert !unsafe?("64:ff9b::101:1"), "1.1.0.1 behind NAT64 should be allowed"
  end

  def test_plugin_ssrf_filter_nat64_embedded_unsafe_ipv4_filtered
    {
      "64:ff9b::" => "0.0.0.0",
      "64:ff9b::1:1" => "0.1.0.1",
      "64:ff9b::a00:1" => "10.0.0.1",
      "64:ff9b::7f00:1" => "127.0.0.1",
      "64:ff9b::a9fe:a9fe" => "169.254.169.254",
      "64:ff9b::ac10:1" => "172.16.0.1",
      "64:ff9b::c0a8:101" => "192.168.1.1",
      "64:ff9b::e000:1" => "224.0.0.1",
      "64:ff9b::ffff:ffff" => "255.255.255.255",
    }.each do |address, embedded|
      assert unsafe?(address), "#{embedded} behind NAT64 (#{address}) should be filtered"
    end
  end

  def test_plugin_ssrf_filter_6to4_embedded_public_ipv4_allowed
    assert !unsafe?("2002:808:808::"), "8.8.8.8 behind 6to4 should be allowed"
    assert !unsafe?("2002:808:808:1:2:3:4:5"), "8.8.8.8 behind 6to4 should be allowed (any host in the /48)"
  end

  def test_plugin_ssrf_filter_6to4_embedded_unsafe_ipv4_filtered
    {
      "2002:0:1::" => "0.0.0.1",
      "2002:a00:1::" => "10.0.0.1",
      "2002:7f00:1::1" => "127.0.0.1",
      "2002:a9fe:a9fe::1" => "169.254.169.254",
      "2002:c0a8:101::1" => "192.168.1.1",
      "2002:c058:6301::1" => "192.88.99.1",
    }.each do |address, embedded|
      assert unsafe?(address), "#{embedded} behind 6to4 (#{address}) should be filtered"
    end
  end

  def test_plugin_ssrf_filter_other_ipv6_unchanged
    assert !unsafe?("2001:4860:4860::8888")
    assert unsafe?("::1")
    assert unsafe?("fe80::1")
    assert unsafe?("fc00::1")
    assert unsafe?("2001:db8::1")
    assert unsafe?("100::1")
    assert unsafe?("2001::1")
  end

  def test_plugin_ssrf_filter_nat64_embedded_unsafe_ipv4_blocks_request
    session = HTTPX.plugin(:ssrf_filter)
    response = session.get("http://example.com", addresses: %w[64:ff9b::7f00:1])
    verify_error_response(response, HTTPX::ServerSideRequestForgeryError)
    response = session.get("http://example.com", addresses: %w[2002:a9fe:a9fe::1])
    verify_error_response(response, HTTPX::ServerSideRequestForgeryError)
  end

  private

  def unsafe?(address)
    HTTPX.plugin(:ssrf_filter)
    Plugins::SsrfFilter.unsafe_ip_address?(IPAddr.new(address))
  end
end
