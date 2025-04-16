# frozen_string_literal: true

require "openssl"

module HTTPX
  TLSError = OpenSSL::SSL::SSLError

  class SSL < TCP
    tls_options = { alpn_protocols: %w[h2 http/1.1].freeze }
    # TODO: remove when dropping support for jruby-openssl < 0.15.4
    # https://github.com/jruby/jruby-openssl/issues/284
    tls_options[:verify_hostname] = true if RUBY_ENGINE == "jruby" && JOpenSSL::VERSION < "0.15.4"
    TLS_OPTIONS = tls_options.freeze

    # whether OpenSSL::SSL::SSLSocket accepts IO-like objects (old openssl versions only support fd-backed IO objects).
    IO_LIKE_SUPPORTED = begin
      OpenSSL::SSL::SSLSocket.new(Object.new, OpenSSL::SSL::SSLContext.new)
      true
    rescue StandardError
      false
    end

    attr_writer :ssl_session

    def initialize(_, _, options)
      super

      @ssl_session = @session_new_cb = nil

      ctx_options = TLS_OPTIONS
      ctx_options = ctx_options.merge(options.ssl) if options.ssl && !options.ssl.empty?
      @sni_hostname = (ctx_options.delete(:hostname) if ctx_options.key?(:hostname)) || @hostname

      if @keep_open && @io.is_a?(OpenSSL::SSL::SSLSocket)
        # externally initiated ssl socket
        @ctx = @io.context
        @state = :negotiated
      else
        @ctx = OpenSSL::SSL::SSLContext.new
        @ctx.set_params(ctx_options)
        unless @ctx.session_cache_mode.nil? # a dummy method on JRuby
          @ctx.session_cache_mode =
            OpenSSL::SSL::SSLContext::SESSION_CACHE_CLIENT | OpenSSL::SSL::SSLContext::SESSION_CACHE_NO_INTERNAL_STORE
        end
        init_session_new_cb

        yield(self) if block_given?
      end

      @verify_hostname = @ctx.verify_hostname
    end

    def ssl_socket
      @io if @io.is_a?(OpenSSL::SSL::SSLSocket)
    end

    if OpenSSL::SSL::SSLContext.method_defined?(:session_new_cb=)
      # sets the ssl session callback to be picked up by the ssl context.
      def session_new_cb(&pr)
        @session_new_cb = pr
      end

      # sets the ssl context's new session callback, which points at @session_new_cb when available.
      def init_session_new_cb
        @ctx.session_new_cb = proc { |_, sess| @session_new_cb&.call(sess) }
      end
    else
      # session_new_cb not implemented under JRuby
      def session_new_cb; end

      def init_session_new_cb; end
    end

    private :init_session_new_cb

    def protocol
      return super unless @io.is_a?(OpenSSL::SSL::SSLSocket)

      @io.alpn_protocol || super
    end

    if RUBY_ENGINE == "jruby"
      # in jruby, alpn_protocol may return ""
      # https://github.com/jruby/jruby-openssl/issues/287
      def protocol
        return super unless @io.is_a?(OpenSSL::SSL::SSLSocket)

        proto = @io.alpn_protocol

        return super if proto.nil? || proto.empty?

        proto
      end
    end

    def can_verify_peer?
      @ctx.verify_mode == OpenSSL::SSL::VERIFY_PEER
    end

    def verify_hostname(host)
      return false if @ctx.verify_mode == OpenSSL::SSL::VERIFY_NONE
      # @type ivar @io: OpenSSL::SSL::SSLSocket
      return false if !@io.respond_to?(:peer_cert) || (peer_cert = @io.peer_cert).nil?

      OpenSSL::SSL.verify_certificate_identity(peer_cert, host)
    end

    def connected?
      @state == :negotiated
    end

    def ssl_session_expired?
      ssl_session = @ssl_session

      ssl_session.nil? || Process.clock_gettime(Process::CLOCK_REALTIME) >= (ssl_session.time.to_f + ssl_session.timeout)
    end

    def connect
      return if @state == :negotiated

      unless @state == :connected
        super
        return unless @state == :connected
      end

      @io = build_ssl_socket unless @io.is_a?(OpenSSL::SSL::SSLSocket)
      try_ssl_connect
    end

    def try_ssl_connect
      # @type ivar @io: OpenSSL::SSL::SSLSocket
      ret = @io.connect_nonblock(exception: false)
      log(level: 3, color: :cyan) { "TLS CONNECT: #{ret}..." }
      case ret
      when :wait_readable
        @interests = :r
        return
      when :wait_writable
        @interests = :w
        return
      end
      @io.post_connection_check(@sni_hostname) if @ctx.verify_mode != OpenSSL::SSL::VERIFY_NONE && @verify_hostname
      transition(:negotiated)
      @interests = :w
    end

    private

    def build_ssl_socket(socket = @io)
      if (hostname_is_ip = (@ip == @sni_hostname)) && @ctx.verify_hostname
        # IPv6 address would be "[::1]", must turn to "0000:0000:0000:0000:0000:0000:0000:0001" for cert SAN check
        @sni_hostname = @ip.to_string
        # IP addresses in SNI is not valid per RFC 6066, section 3.
        @ctx.verify_hostname = false
      end

      io = OpenSSL::SSL::SSLSocket.new(socket, @ctx)

      io.hostname = @sni_hostname unless hostname_is_ip
      io.session = @ssl_session unless ssl_session_expired?
      io.sync_close = true
      io
    end

    def transition(nextstate)
      case nextstate
      when :negotiated
        return unless @state == :connected

      when :closed
        return unless @state == :negotiated ||
                      @state == :connected
      end
      do_transition(nextstate)
    end

    def log_transition_state(nextstate)
      return super unless nextstate == :negotiated

      # @type ivar @io: OpenSSL::SSL::SSLSocket

      server_cert = @io.peer_cert #: OpenSSL::X509::Certificate

      "#{super}\n\n" \
        "SSL connection using #{@io.ssl_version} / #{Array(@io.cipher).first}\n" \
        "ALPN, server accepted to use #{protocol}\n" \
        "Server certificate:\n " \
        "subject: #{log_redact(server_cert.subject)}\n " \
        "start date: #{log_redact(server_cert.not_before)}\n " \
        "expire date: #{log_redact(server_cert.not_after)}\n " \
        "issuer: #{log_redact(server_cert.issuer)}\n " \
        "SSL certificate verify ok."
    end
  end
end
