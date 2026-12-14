# frozen_string_literal: true

module HTTPX
  module Plugins
    #
    # This plugin adds support for using the experimental QUERY HTTP method
    #
    # https://gitlab.com/os85/httpx/wikis/Query
    module Query
      module InstanceMethods
        # sends a QUERY request for the given +uri+, using +options+ for each.
        def query(*uri, **options)
          request("QUERY", uri, **options)
        end
      end

      module RequestMethods
        # QUERY is safe and idempotent (draft-ietf-httpbis-safe-method-w-body).
        def idempotent?
          super || @verb == "QUERY"
        end
      end
    end

    register_plugin :query, Query
  end
end
