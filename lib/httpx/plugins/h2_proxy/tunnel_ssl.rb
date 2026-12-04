# frozen_string_literal: true

module HTTPX
  module Plugins
    module H2Proxy
      # TLS socket for a tunnel to an https:// origin, relies on openssl's IO-like interface.
      class TunnelSSL < SSL
        include TunnelIO

        # there's no socket to connect to before the CONNECT stream is established.
        def connect
          return unless @stream_io

          super
        end
      end
    end
  end
end
