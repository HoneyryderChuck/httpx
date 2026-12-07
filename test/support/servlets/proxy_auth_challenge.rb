# frozen_string_literal: true

require_relative "test"

# Origin which challenges for proxy credentials, as if it were a proxy, and records the
# "proxy-authorization" headers it receives.
class ProxyAuthChallengeServer < TestServer
  attr_reader :proxy_authorizations

  def initialize(options = {})
    super

    @proxy_authorizations = []

    mount_proc("/") do |req, res|
      @proxy_authorizations << req["proxy-authorization"]
      res.status = 407
      res["Proxy-Authenticate"] = 'Digest realm="origin", nonce="abc123", qop="auth", algorithm=MD5'
      res.body = "proxy auth required"
    end
  end
end
