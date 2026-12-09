# frozen_string_literal: true

require "webrick/httpproxy"
require_relative "test"

class ConnectProxyServer < WEBrick::HTTPProxyServer
  REALM = "Proxy World"

  # +digest_auth+ :: when set (ex: <tt>{ username: "user", password: "pass" }</tt>), requires proxy
  #                  (digest) authentication with those credentials.
  def initialize(options = {})
    default_options = {
      :BindAddress => "127.0.0.1",
      :Port => 0,
    }

    if (digest_auth = options.delete(:digest_auth))
      authenticator = WEBrick::HTTPAuth::ProxyDigestAuth.new(
        Realm: REALM,
        UserDB: proxy_user_db(**digest_auth),
        AutoReloadUserDB: false,
        Logger: Logger.new(File::NULL)
      )
      default_options[:ProxyAuthProc] = authenticator.method(:authenticate)
    end

    unless options.delete(:debug)
      default_options[:AccessLog] = []
      default_options[:Logger] = Logger.new(File::NULL)
    end

    super(default_options.merge(options))
  end

  def origin
    sock = listeners.first
    _, port, ip, _ = sock.addr
    URI::HTTP.build(host: ip, port: port)
  end

  def port
    origin.port
  end

  def connect_requests
    @connect_requests ||= []
  end

  private

  def proxy_user_db(username:, password:)
    Tempfile.create("test_httpx_proxy_digest_auth") do |tmpfile|
      tmpfile.close
      user_db = WEBrick::HTTPAuth::Htpasswd.new(tmpfile.path)
      user_db.auth_type = WEBrick::HTTPAuth::DigestAuth
      user_db.set_passwd(REALM, username, password)
      user_db
    end
  end

  def do_CONNECT(req, res) # rubocop:disable Naming/MethodName
    connect_requests << req.unparsed_uri
    super
  end
end
