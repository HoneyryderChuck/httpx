# frozen_string_literal: true

require "webrick/httpproxy"
require_relative "test"

class ConnectProxyServer < WEBrick::HTTPProxyServer
  def initialize(options = {})
    default_options = {
      :BindAddress => "127.0.0.1",
      :Port => 0,
    }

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

  def connect_requests
    @connect_requests ||= []
  end

  private

  def do_CONNECT(req, res) # rubocop:disable Naming/MethodName
    connect_requests << req.unparsed_uri
    super
  end
end
