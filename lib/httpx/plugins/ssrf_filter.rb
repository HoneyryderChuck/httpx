# frozen_string_literal: true

module HTTPX
  class ServerSideRequestForgeryError < Error; end

  module Plugins
    #
    # This plugin adds support for preventing Server-Side Request Forgery attacks.
    #
    # https://gitlab.com/os85/httpx/wikis/Server-Side-Request-Forgery-Filter
    #
    module SsrfFilter
      module IPAddrExtensions
        refine IPAddr do
          def prefixlen
            mask_addr = @mask_addr
            raise "Invalid mask" if mask_addr.zero?

            mask_addr >>= 1 while mask_addr.nobits?(0x1)

            length = 0
            while mask_addr & 0x1 == 0x1
              length += 1
              mask_addr >>= 1
            end

            length
          end
        end
      end

      using IPAddrExtensions

      # https://en.wikipedia.org/wiki/Reserved_IP_addresses
      IPV4_BLACKLIST = [
        IPAddr.new("0.0.0.0/8"), # Current network (only valid as source address)
        IPAddr.new("10.0.0.0/8"), # Private network
        IPAddr.new("100.64.0.0/10"), # Shared Address Space
        IPAddr.new("127.0.0.0/8"), # Loopback
        IPAddr.new("169.254.0.0/16"), # Link-local
        IPAddr.new("172.16.0.0/12"), # Private network
        IPAddr.new("192.0.0.0/24"), # IETF Protocol Assignments
        IPAddr.new("192.0.2.0/24"), # TEST-NET-1, documentation and examples
        IPAddr.new("192.88.99.0/24"), # 6to4 relay anycast (deprecated, RFC 7526)
        IPAddr.new("192.168.0.0/16"), # Private network
        IPAddr.new("198.18.0.0/15"), # Network benchmark tests
        IPAddr.new("198.51.100.0/24"), # TEST-NET-2, documentation and examples
        IPAddr.new("203.0.113.0/24"), # TEST-NET-3, documentation and examples
        IPAddr.new("224.0.0.0/4"), # IP multicast (former Class D network)
        IPAddr.new("240.0.0.0/4"), # Reserved (former Class E network)
        IPAddr.new("255.255.255.255"), # Broadcast
      ].freeze

      # NAT64 local-use prefix (RFC 8215), uses RFC 6052 /48 encoding (checked at runtime).
      NAT64_LOCAL_PREFIX = ::IPAddr.new("64:ff9b:1::/48").freeze

      IPV6_BLACKLIST = ([
        IPAddr.new("::1/128"), # Loopback
        IPAddr.new("100::/64"), # Discard prefix (RFC 6666)
        IPAddr.new("2001::/32"), # Teredo tunneling
        IPAddr.new("2001:10::/28"), # Deprecated (previously ORCHID)
        IPAddr.new("2001:20::/28"), # ORCHIDv2
        IPAddr.new("2001:db8::/32"), # Addresses used in documentation and example source code
        IPAddr.new("fc00::/7"), # Unique local address
        IPAddr.new("fe80::/10"), # Link-local address
        IPAddr.new("ff00::/8"), # Multicast
      ] + IPV4_BLACKLIST.flat_map do |ipaddr|
        prefixlen = ipaddr.prefixlen

        ipv4_compatible = ipaddr.ipv4_compat.mask(96 + prefixlen)
        ipv4_mapped = ipaddr.ipv4_mapped.mask(80 + prefixlen)

        # IPv4-translated (RFC 2765): ::ffff:0:x.x.x.x/96+n
        ipv4_translated  = IPAddr.new("::ffff:0:#{ipaddr}").mask(96 + prefixlen)
        # NAT64 well-known prefix (RFC 6052): 64:ff9b::x.x.x.x/96+n
        nat64_well_known = IPAddr.new("64:ff9b::#{ipaddr}").mask(96 + prefixlen)

        [ipv4_compatible, ipv4_mapped, ipv4_translated, nat64_well_known]
      end).freeze

      # IPv6 prefixes which embed an IPv4 address, mapped to the number of bits the embedded address is shifted by.
      # These are only filtered when the IPv4 address embedded in them is filtered.
      IPV4_EMBEDDING_PREFIXES = {
        IPAddr.new("64:ff9b::/96") => 0, # IPv4/IPv6 translation, NAT64 (RFC 6052)
        IPAddr.new("2002::/16") => 80, # 6to4 (RFC 3056)
      }.freeze

      class << self
        def subplugins
          {
            proxy: SsrfFilterProxy,
          }
        end

        def extra_options(options)
          options.merge(allowed_schemes: %w[https http])
        end

        def unsafe_ip_address?(ipaddr)
          range = ipaddr.to_range
          return true if range.first != range.last

          if ipaddr.ipv6?
            IPV4_EMBEDDING_PREFIXES.each do |prefix, shift|
              next unless prefix.include?(ipaddr)

              return unsafe_ip_address?(IPAddr.new((ipaddr.to_i >> shift) & 0xffff_ffff, Socket::AF_INET))
            end

            return IPV6_BLACKLIST.any? { |r| r.include?(ipaddr) }
          end

          IPV4_BLACKLIST.any? { |r| r.include?(ipaddr) } # then it's IPv4
        end
      end

      # adds support for the following options:
      #
      # :allowed_schemes :: list of URI schemes allowed (defaults to <tt>["https", "http"]</tt>)
      # :extra_unsafe_ranges :: A list of IP ranges (or addresses) that will be filtered, in addition to the defaults
      # :safe_private_ranges :: A list of IP ranges (or addresses) that will not be filtered, even if they'd be filtered by default
      module OptionsMethods
        private

        def option_allowed_schemes(value)
          Array(value)
        end

        def option_extra_unsafe_ranges(value)
          Array(value).map { |v| v.is_a?(IPAddr) ? v : IPAddr.new(v) }
        end

        def option_safe_private_ranges(value)
          Array(value).map { |v| v.is_a?(IPAddr) ? v : IPAddr.new(v) }
        end
      end

      module InstanceMethods
        def send_requests(*requests)
          # @type ivar @options: ssrfFilterOptions
          responses = requests.map do |request|
            next if @options.allowed_schemes.include?(request.uri.scheme)

            error = ServerSideRequestForgeryError.new("#{request.uri} URI scheme not allowed")
            error.set_backtrace(caller)
            response = ErrorResponse.new(request, error)
            request.response = response
            request.emit_response(response)
            response
          end
          allowed_requests = requests.select { |req| responses[requests.index(req)].nil? }
          allowed_responses = super(*allowed_requests)
          allowed_responses.each_with_index do |res, idx|
            req = allowed_requests[idx]
            responses[requests.index(req)] = res
          end

          responses
        end
      end

      module ConnectionMethods
        def initialize(*)
          begin
            super
          rescue ServerSideRequestForgeryError => e
            # may raise when IPs are passed as options via :addresses
            throw(:resolve_error, e)
          end
        end

        def addresses=(addrs)
          # @type ivar @options: ssrfFilterOptions
          unless skip_ssrf_filter?
            addrs = addrs.reject do |ipaddr|
              ipaddr = ipaddr.address
              next false if @options.safe_private_ranges&.any? { |r| r.include?(ipaddr) }

              SsrfFilter.unsafe_ip_address?(ipaddr) || @options.extra_unsafe_ranges&.any? { |r| r.include?(ipaddr) }
            end

            raise ServerSideRequestForgeryError, "#{@origin.host} has no allowed IP addresses" if addrs.empty?
          end
          super
        end

        private

        def skip_ssrf_filter?
          false
        end
      end

      module SsrfFilterProxy
        module ConnectionMethods
          private

          def skip_ssrf_filter?
            return false unless @proxy_uri

            log(level: 2) { "skipping SSRF filter for proxied connection..." }
            true
          end
        end
      end
    end

    register_plugin :ssrf_filter, SsrfFilter
  end
end
