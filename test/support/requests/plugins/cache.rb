# frozen_string_literal: true

require "securerandom"

module Requests
  module Plugins
    module Cache
      def test_plugin_cache_options
        cache_client = HTTPX.plugin(:cache, response_cache_store: :store)
        assert cache_client.class.default_options.response_cache_store.is_a?(HTTPX::Plugins::Cache::Store)
        cache_client = HTTPX.plugin(:cache, response_cache_store: :file_store)
        assert cache_client.class.default_options.response_cache_store.is_a?(HTTPX::Plugins::Cache::FileStore)
        assert_raises(TypeError) { HTTPX.plugin(:cache, on_cache_hit: 1) }
      end

      def test_plugin_cache_cacheable_request_and_response
        cache_client = HTTPX.plugin(
          :cache,
          cache_key: ->(req) { req.uri.path },
          cacheable_request: ->(req) { req.uri.path.end_with?("/200", "/202") },
          cacheable_response: ->(_, res) { res.status == 200 },
          valid_cached_response: ->(_, _) { true },
        )

        cacheable_request_uri = build_uri("/status/200")
        uncacheable_request_uri = build_uri("/status/201")
        uncacheable_response_uri = build_uri("/status/202")

        # cacheable request path

        original = cache_client.get(cacheable_request_uri)
        verify_status(original, 200)
        cached = cache_client.get(cacheable_request_uri)
        verify_status(cached, 200)
        assert original.body == cached.body
        cache_client.clear_response_cache
        uncached = cache_client.get(cacheable_request_uri)
        verify_status(uncached, 200)
        assert uncached != original

        # uncacheable request
        original = cache_client.get(uncacheable_request_uri)
        verify_status(original, 201)
        uncached = cache_client.get(uncacheable_request_uri)
        verify_status(uncached, 201)
        assert uncached != original

        # uncacheable response
        original = cache_client.get(uncacheable_response_uri)
        verify_status(original, 202)
        uncached = cache_client.get(uncacheable_response_uri)
        verify_status(uncached, 202)
        assert uncached != original
      end

      def test_plugin_cache_ttl
        cache_client = new_cache_client(cache_ttl: 2)
        uri = build_uri("/get")

        original = cache_client.get(uri)
        verify_status(original, 200)
        cached = cache_client.get(uri)
        verify_status(cached, 200)
        assert cached.cached?
        assert original.body == cached.body

        sleep(3)

        uncached = cache_client.get(uri)
        verify_status(uncached, 200)
        assert !uncached.cached?
        assert uncached != original
      ensure
        cache_client&.clear_response_cache
      end

      def test_plugin_cache_ttl_zero
        zero_ttl_client = new_cache_client(cache_ttl: 0)
        zero_ttl_response = zero_ttl_client.get(build_uri("/get"))
        verify_status(zero_ttl_response, 200)
        assert !zero_ttl_response.cached?
      end

      def test_plugin_cache_ttl_zero_skips_cached_responses
        uri = build_uri("/get")
        store = HTTPX::Plugins::Cache::Store.new
        cache_client = new_cache_client(cache_ttl: 2).with(response_cache_store: store)
        verify_status(cache_client.get(uri), 200)

        zero_ttl_response = cache_client.with(cache_ttl: 0).get(uri)
        verify_status(zero_ttl_response, 200)
        assert !zero_ttl_response.cached?
      ensure
        cache_client&.clear_response_cache
      end

      def test_plugin_cache_callbacks
        events = []
        cache_client = new_cache_client(cache_ttl: 2).with(
          on_cache_hit: ->(_, res) { events << [:hit, res.cached?] },
          on_cache_miss: ->(_) { events << [:miss] },
          on_cache_set: ->(_, res) { events << [:set, res.cached?] },
        )
        uri = build_uri("/get")

        verify_status(cache_client.get(uri), 200)
        verify_status(cache_client.get(uri), 200)

        assert events == [[:miss], [:set, false], [:hit, true]]
      ensure
        cache_client&.clear_response_cache
      end

      def test_plugin_cache_error_response
        unavailable_host = URI(origin("localhost"))
        unavailable_host.port = next_available_port
        client = new_cache_client(cache_ttl: 2)
        request = client.build_request("GET", unavailable_host.to_s)
        response = client.request(request)

        verify_error_response(response, /Connection refused| not available/)
        assert request.options.response_cache_store.get(request).nil?
      end

      def test_plugin_cache_per_request_options_reuse_connection
        uri = build_uri("/get")
        session = HTTPX.plugin(SessionWithPool).plugin(:persistent).plugin(:cache)

        3.times do |i|
          response = session.get(
            uri,
            cache_key: ->(_) { "per-request-#{i}" },
            cacheable_request: ->(_) { true },
            cacheable_response: ->(_, res) { res.status == 200 },
            on_cache_miss: ->(_) {},
          )
          verify_status(response, 200)
        end

        assert session.pool.connections.size == 1, "requests with different cache options should share a connection"
      ensure
        session&.close
      end

      private

      def new_cache_client(cache_ttl:)
        HTTPX.plugin(
          :cache,
          cache_ttl: cache_ttl,
          cache_key: ->(req) { req.uri.to_s },
          cacheable_request: ->(_) { true },
          cacheable_response: ->(_, res) { res.status == 200 },
          valid_cached_response: ->(_, _) { true },
        )
      end
    end
  end
end
