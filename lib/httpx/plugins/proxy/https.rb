# frozen_string_literal: true

module HTTPX
  module Plugins
    module Proxy
      module HTTPS
        class << self
          def load_dependencies(klass)
            unless SSL::IO_LIKE_SUPPORTED
              raise Error, "HTTPS proxies require an openssl gem version which supports IO-like objects " \
                           "as the underlying socket (https://github.com/ruby/openssl/pull/736)"
            end

            klass.plugin(:"proxy/http") unless defined?(HTTP)
          end

          def extra_options(options)
            options.merge(supported_proxy_protocols: options.supported_proxy_protocols + %w[https])
          end
        end
      end
    end
    register_plugin :"proxy/https", Proxy::HTTPS
  end
end
