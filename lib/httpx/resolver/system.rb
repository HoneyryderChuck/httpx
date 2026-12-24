# frozen_string_literal: true

require "resolv"

module HTTPX
  # Implementation of a synchronous name resolver which relies on the system resolver,
  # which is lib'c getaddrinfo function (abstracted in ruby via Addrinfo.getaddrinfo).
  #
  # Its main advantage is relying on the reference implementation for name resolution
  # across most/all OSs which deploy ruby (it's what TCPSocket also uses), its main
  # disadvantage is the inability to set timeouts / check socket for readiness events,
  # hence why each lookup runs in a thread which signals the selector loop via a pipe, while
  # timeouts and retries are handled by the selector, as in the native resolver.
  #
  class Resolver::System < Resolver::Resolver
    using URIExtensions

    RESOLV_ERRORS = [Resolv::ResolvError,
                     Resolv::DNS::Requester::RequestError,
                     Resolv::DNS::EncodeError,
                     Resolv::DNS::DecodeError].freeze

    class << self
      def multi?
        false
      end
    end

    attr_reader :state

    def initialize(options)
      super(0, options)
      @resolver_options = @options.resolver_options
      timeouts = @resolver_options[:timeouts] || Resolver::RESOLVE_TIMEOUT
      @_timeouts = Array(timeouts)
      @timeouts = []
      @th = @connection = @timer = @pipe_read = @pipe_write = nil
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
      return unless @connection

      :r
    end

    def timeout; end

    def handle_socket_timeout(interval); end

    def lazy_resolve(connection)
      @connections << connection
      resolve

      return if empty?

      @current_session.select_resolver(self, @current_selector)
    end

    def early_resolve(_, **) # rubocop:disable Naming/PredicateMethod
      false
    end

    private

    def transition(nextstate)
      case nextstate
      when :open
        return unless @state == :closed

        @pipe_read, @pipe_write = IO.pipe
      when :closed
        return unless @state == :open

        end_lookup
        @pipe_write.close
        @pipe_read.close
      end
      @state = nextstate
    end

    def consume
      event = @pipe_read.read_nonblock(1, exception: false)

      return if event == :wait_readable

      raise ResolveError, "socket pipe closed unexpectedly" if event.nil?

      thread = @th
      connection = @connection
      # the pipe is only a wakeup, the answer belongs to the current lookup (if it's done already).
      return unless (answer = thread[:answer])

      end_lookup
      @connections.delete(connection)

      if answer.is_a?(StandardError)
        emit_resolve_error(connection, connection.peer.host, answer)
      else
        emit_addrinfos(connection, answer)
      end

      close_or_resolve
    rescue Error, IOError, SystemCallError => e
      on_error(e)
    end

    def emit_addrinfos(connection, addrinfos)
      families = connection.options.ip_families || Resolver.supported_ip_families
      supported = addrinfos.select { |addrinfo| families.include?(addrinfo.afamily) }

      # accept IPv6 even if unsupported (i.e. a loopback/link-local address in a host without IPv6 connectivity)
      # unless explicitly set.
      addrinfos = supported if connection.options.ip_families || !supported.empty?

      return emit_resolve_error(connection) if addrinfos.empty?

      # the connection tries the last address first, so IPv6 goes last.
      ipv6, ipv4 = addrinfos.partition(&:ipv6?)
      family = ipv6.empty? ? Socket::AF_INET : Socket::AF_INET6

      catch(:coalesced) { emit_addresses(connection, family, [*ipv4, *ipv6].map(&:ip_address).uniq) }
    end

    def resolve
      @connections.shift until @connections.empty? || @connections.first.state != :closed

      connection = @connections.first

      raise Error, "no URI to resolve" unless connection

      return if @connection # inflight already

      @timeouts = @_timeouts.dup
      async_resolve(connection)
    end

    def async_resolve(connection)
      hostname = connection.peer.hostname
      scheme = connection.origin.scheme
      log do
        "resolver: resolve IDN #{connection.peer.non_ascii_hostname} as #{hostname}"
      end if connection.peer.non_ascii_hostname

      transition(:open)

      log { "resolver: query for #{hostname}" }

      thread = @th = Thread.start(@pipe_write) do |pipe_write|
        Thread.current.report_on_exception = false
        Thread.current[:answer] = begin
          __addrinfo_resolve(hostname, scheme)
        rescue StandardError => e
          e
        end
        pipe_write.putc(1)
      rescue IOError
        # the resolver was closed in the meantime.
      end
      @connection = connection

      return unless (interval = @timeouts.shift)

      @timer = @current_selector.after(interval) do
        # a timer cancelled by another one of the same pass still fires
        retry_or_timeout(connection, interval) if @th.equal?(thread)
      end
    end

    def retry_or_timeout(connection, interval)
      end_lookup

      return async_resolve(connection) unless @timeouts.empty?

      @connections.delete(connection)
      error = ResolveTimeoutError.new(interval, "Timed out while resolving #{connection.peer.host}")
      emit_resolve_error(connection, connection.peer.host, error)
      close_or_resolve
    end

    def end_lookup
      @timer.cancel if @timer
      # on jruby, killing a thread which answered already can close the pipe.
      @th.kill if @th && !@th[:answer]
      @timer = @th = @connection = nil
    end

    def close_or_resolve
      # drop already closed connections
      @connections.shift until @connections.empty? || @connections.first.state != :closed

      if @connections.empty?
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
