# frozen_string_literal: true

module HTTPX
  module Plugins
    module H2Proxy
      # plaintext IO for a tunnel to an http:// origin.
      class TunnelTCP < TCP
        include TunnelIO

        def connect; end
      end
    end
  end
end
