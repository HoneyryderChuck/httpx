# frozen_string_literal: true

require_relative "assertion_helpers"

module HTTPHelpers
  include ResponseHelpers

  HTTPBIN_MULTI_VALUE_KEYS = %w[args headers form files].freeze

  HTTPBIN_DATA_URL = /\Adata:(?<mime>[^;,]+);base64,(?<data>.*)\z/m.freeze

  private

  def build_uri(suffix = "/", uri_origin = origin)
    "#{uri_origin}#{suffix || "/"}"
  end

  # returns the old format in which httpbin returns the response. go-httpbin messes it up.
  def json_body(response)
    raise response.error if response.is_a?(HTTPX::ErrorResponse)

    body = JSON.parse(response.body.to_s)
    return body unless body.is_a?(Hash)

    # go-httpbin returns every value of these as an array; single values are unwrapped, so that
    # tests can compare against plain strings (repeated keys stay as arrays).
    HTTPBIN_MULTI_VALUE_KEYS.each do |key|
      next unless body[key].is_a?(Hash)

      body[key] = body[key].transform_values { |v| v.is_a?(Array) && v.size == 1 ? v.first : v }
    end
    body["data"] = httpbin_data(body["data"]) if body["data"].is_a?(String)
    # go-httpbin percent-encodes the query string of the request url.
    body["url"] = body["url"].gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr } if body["url"].is_a?(String)
    body
  end

  # go-httpbin returns non-text request bodies as data urls, base64-encoded with the url-safe alphabet;
  # bodies which are valid UTF-8 are returned as strings, and the rest as data urls with the standard alphabet.
  def httpbin_data(data)
    match = HTTPBIN_DATA_URL.match(data)
    return data unless match

    decoded = Base64.urlsafe_decode64(match[:data])
    return decoded.force_encoding(Encoding::UTF_8) if decoded.dup.force_encoding(Encoding::UTF_8).valid_encoding?

    "data:#{match[:mime]};base64,#{Base64.strict_encode64(decoded)}"
  end

  def httpbin
    ENV.fetch("HTTPBIN_HOST", "nghttp2.org/httpbin")
  end

  def httpbin_no_proxy
    URI(ENV.fetch("HTTPBIN_NO_PROXY_HOST", "#{scheme}httpbin.org"))
  end

  def origin(orig = httpbin)
    "#{scheme}#{orig}"
  end

  def next_available_port
    server = TCPServer.new("localhost", 0)
    server.addr[1]
  ensure
    server.close
  end

  def tls?
    scheme == "https://"
  end
end
