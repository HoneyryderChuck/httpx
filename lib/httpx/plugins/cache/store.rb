# frozen_string_literal: true

module HTTPX::Plugins
  module Cache
    # Implementation of a thread-safe in-memory cache store.
    class Store
      def initialize
        @store = {}
        @store_mutex = Thread::Mutex.new
      end

      def clear
        @store_mutex.synchronize { @store.clear }
      end

      def get(request)
        key = request.response_cache_key

        @store_mutex.synchronize do
          response, stored_at = @store[key]

          next unless response

          if expired?(stored_at, request.options.cache_ttl)
            @store.delete(key)
            next
          end

          response
        end
      end

      def set(request, response)
        @store_mutex.synchronize do
          cached_response, _ = @store[request.response_cache_key]

          cached_response.close if cached_response

          @store[request.response_cache_key] = [response, HTTPX::Utils.now]
        end
      end

      private

      def expired?(stored_at, ttl)
        return false if ttl == Float::INFINITY

        (HTTPX::Utils.now - stored_at) >= ttl
      end
    end
  end
end
