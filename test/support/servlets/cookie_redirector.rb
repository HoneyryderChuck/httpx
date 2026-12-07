# frozen_string_literal: true

require "json"
require_relative "test"

# GET /redirect?to=<url>[&set=<set-cookie>] :: redirects to +to+, optionally setting a cookie.
# GET /echo :: responds with the received "cookie" and "authorization" headers, as JSON.
class CookieRedirectorServer < TestServer
  class RedirectApp < WEBrick::HTTPServlet::AbstractServlet
    def do_GET(req, res) # rubocop:disable Naming/MethodName
      res["set-cookie"] = req.query["set"] if req.query["set"]
      res.set_redirect(WEBrick::HTTPStatus::Found, req.query["to"])
    end
  end

  class EchoApp < WEBrick::HTTPServlet::AbstractServlet
    def do_GET(req, res) # rubocop:disable Naming/MethodName
      res.body = JSON.dump("cookie" => req["cookie"], "authorization" => req["authorization"])
    end
  end

  def self.redirect_uri(origin, to, set: nil)
    query = { "to" => to }
    query["set"] = set if set
    "#{origin}/redirect?#{URI.encode_www_form(query)}"
  end

  def initialize(options = {})
    super
    mount("/redirect", RedirectApp)
    mount("/echo", EchoApp)
  end

  def localhost_origin
    "http://localhost:#{listeners.first.addr[1]}"
  end
end
