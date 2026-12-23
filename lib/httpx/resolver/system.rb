# frozen_string_literal: true

require "resolv"

module HTTPX
  # Implementation of a synchronous name resolver which relies on the system resolver,
  # which is lib'c getaddrinfo function (abstracted in ruby via Addrinfo.getaddrinfo).
  #
  # Its main advantage is relying on the reference implementation for name resolution
  # across most/all OSs which deploy ruby (it's what TCPSocket also uses), its main
  # disadvantage is the inability to set timeouts / check socket for readiness events,
  # hence why it relies on using the Timeout module, which poses a lot of problems for
  # the selector loop, specially when network is unstable.
  #
  class Resolver::System < Resolver::Resolver
    using URIExtensions

    RESOLV_ERRORS = [Resolv::ResolvError,
                     Resolv::DNS::Requester::RequestError,
                     Resolv::DNS::EncodeError,
                     Resolv::DNS::DecodeError].freeze

    DONE = 1
    ERROR = 2

    class AddrinfoTimeoutError < StandardError
    end

    class << self
      def multi?
        false
      end
    end

    attr_reader :state

    def initialize(options)
      super(0, options)
      @resolver_options = @options.resolver_options
      resolv_options = @resolver_options.dup
      timeouts = resolv_options.delete(:timeouts) || Resolver::RESOLVE_TIMEOUT
      @_timeouts = Array(timeouts)
      @timeouts = Hash.new { |tims, host| tims[host] = @_timeouts.dup }
      resolv_options.delete(:cache)
      @queries = []
      @ips = []
      @pipe_mutex = Thread::Mutex.new
      @state = :closed
    end

    def resolvers
      return enum_for(__method__) unless block_given?

      yield self
    end

    def multi
      self
    end

    def empty?
      @connections.empty?
    end

    def close
      transition(:closed)
    end

    def force_close(*)
      close
      @queries.clear
      @timeouts.clear
      @ips.clear
      super
    end

    def closed?
      @state == :closed
    end

    def to_io
      @pipe_read.to_io
    end

    def call
      case @state
      when :open
        consume
      end
      nil
    end

    def closed_for_select?
      @state == :closed
    end

    def interests
      return if @queries.empty?

      :r
    end

    def timeout
      _, connection = @queries.first

      return unless connection

      timeouts = @timeouts[connection.peer.host]

      return if timeouts.empty?

      log(level: 2) { "resolver #{FAMILY_TYPES[@record_type]}: next timeout #{timeouts.first} secs... (#{timeouts.size - 1} left)" }

      timeouts.first
    end

    def lazy_resolve(connection)
      @connections << connection
      resolve

      return if empty?

      @current_session.select_resolver(self, @current_selector)
    end

    def early_resolve(_, **) # rubocop:disable Naming/PredicateMethod
      false
    end

    def handle_socket_timeout(interval)
      error = HTTPX::ResolveTimeoutError.new(interval, "timed out while waiting on select")
      error.set_backtrace(caller)
      @queries.each do |_, connection| # rubocop:disable Style/HashEachMethods
        emit_resolve_error(connection, connection.peer.host, error) if @connections.delete(connection)
      end

      while (connection = @connections.shift)
        emit_resolve_error(connection, connection.peer.host, error)
      end

      close_or_resolve
    end

    private

    def transition(nextstate)
      case nextstate
      when :open
        return unless @state == :closed

        @timeouts.clear
        @pipe_mutex.synchronize do
          @pipe_read, @pipe_write = IO.pipe
        end
      when :closed
        return unless @state == :open

        @pipe_mutex.synchronize do
          @pipe_write.close
          @pipe_read.close
          # queries and answers which were never consumed belong to a previous round of queries
          @queries.clear
          @ips.clear
        end
      end
      @state = nextstate
    end

    def consume
      return if @connections.empty?

      event = @pipe_read.read_nonblock(1, exception: false)

      return if event == :wait_readable

      raise ResolveError, "socket pipe closed unexpectedly" if event.nil?

      case event.unpack1("C")
      when DONE
        *pair, addrs = @pipe_mutex.synchronize { @ips.pop }
        if pair
          family, connection = pair
          drop_queries(connection)
          @connections.delete(connection)

          catch(:coalesced) { emit_addresses(connection, family, addrs) }
        end
      when ERROR
        *pair, error = @pipe_mutex.synchronize { @ips.pop }
        if pair && error
          _, connection = pair
          drop_queries(connection)
          @connections.delete(connection)

          emit_resolve_error(connection, connection.peer.host, error)
        end
      end

      return disconnect if @connections.empty?

      resolve
    rescue Error, IOError, SystemCallError => e
      on_error(e)
    end

    # a family with no records never answers, so its query would otherwise block #resolve.
    def drop_queries(connection)
      @queries.delete_if { |_, conn| conn == connection }
    end

    def resolve(connection = nil, hostname = nil)
      @connections.shift until @connections.empty? || @connections.first.state != :closed

      connection ||= @connections.first

      raise Error, "no URI to resolve" unless connection

      return unless @queries.empty?

      hostname ||= connection.peer.hostname
      scheme = connection.origin.scheme
      log do
        "resolver: resolve IDN #{connection.peer.non_ascii_hostname} as #{hostname}"
      end if connection.peer.non_ascii_hostname

      transition(:open)

      ip_families = connection.options.ip_families || Resolver.supported_ip_families

      ip_families.each do |family|
        @queries << [family, connection]
      end
      async_resolve(connection, hostname, scheme)
      consume
    end

    def async_resolve(connection, hostname, scheme)
      families = connection.options.ip_families || Resolver.supported_ip_families
      log { "resolver: query for #{hostname}" }
      timeouts = @timeouts[connection.peer.host]
      resolve_timeout = timeouts.first

      Thread.start(@pipe_write) do |pipe_write|
        Thread.current.report_on_exception = false
        begin
          addrs = if resolve_timeout

            Timeout.timeout(resolve_timeout, AddrinfoTimeoutError) do
              __addrinfo_resolve(hostname, scheme)
            end
          else
            __addrinfo_resolve(hostname, scheme)
          end
          addrs = addrs.sort { |a1, a2| a2.afamily <=> a1.afamily }.group_by(&:afamily)

          # accept IPv6 even if unsupported (i.e. a loopback/link-local address in a host without IPv6 connectivity)
          # unless explicitly set.
          if connection.options.ip_families || addrs.keys.any? { |family| families.include?(family) }
            addrs.select! { |family, _| families.include?(family) }
          end

          addrs.each do |family, addresses|
            addresses.map!(&:ip_address)
            addresses.uniq!
            notify(pipe_write, DONE, [family, connection, addresses])
          end
        rescue StandardError => e
          if e.is_a?(AddrinfoTimeoutError)
            timeouts.shift
            retry unless timeouts.empty?
            e = ResolveTimeoutError.new(resolve_timeout, e.message)
            e.set_backtrace(e.backtrace)
          end
          families.each do |family|
            notify(pipe_write, ERROR, [family, connection, e])
          end
        end
      end
      Thread.pass
    end

    # hands an answer over to the main thread, unless the resolver was closed (and perhaps reopened) since
    # the lookup which produced it was started.
    def notify(pipe_write, event, answer)
      @pipe_mutex.synchronize do
        return unless pipe_write.equal?(@pipe_write) && !pipe_write.closed?

        @ips.unshift(answer)
        pipe_write.putc(event)
      end
    end

    def close_or_resolve
      # drop already closed connections
      @connections.shift until @connections.empty? || @connections.first.state != :closed

      if (@connections - @queries.map(&:last)).empty?
        disconnect
      else
        resolve
      end
    end

    def __addrinfo_resolve(host, scheme)
      Addrinfo.getaddrinfo(host, scheme, Socket::AF_UNSPEC, Socket::SOCK_STREAM)
    end
  end
end
