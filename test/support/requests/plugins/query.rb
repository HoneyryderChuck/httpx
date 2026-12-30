# frozen_string_literal: true

module Requests
  module Plugins
    module Query
      def test_plugin_query_deprecated
        session = nil
        assert_output(nil, /DEPRECATION WARNING: the `:query` plugin is deprecated/) do
          session = HTTPX.plugin(:query)
        end
        assert session.respond_to?(:query)
      end
    end
  end
end
