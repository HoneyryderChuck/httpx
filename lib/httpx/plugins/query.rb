# frozen_string_literal: true

module HTTPX
  module Plugins
    #
    # This plugin used to add support for the QUERY HTTP method, which is now supported by default
    # (https://www.rfc-editor.org/rfc/rfc10008.html).
    #
    # @deprecated
    module Query
      class << self
        def load_dependencies(*)
          warn "DEPRECATION WARNING: the `:query` plugin is deprecated, as the QUERY method is now loaded by default."
        end
      end
    end

    register_plugin :query, Query
  end
end
