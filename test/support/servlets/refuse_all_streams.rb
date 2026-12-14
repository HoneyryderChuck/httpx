# frozen_string_literal: true

class RefuseAllStreamsServer < TestHTTP2Server
  attr_reader :connections

  def initialize(refusals: 1, error: :no_error, **kw)
    super(**kw)
    @refusals = refusals
    @error = error
    @connections = 0
    @refused = {}
  end

  private

  def handle_connection(conn, sock)
    super
    @connections += 1

    return unless @refusals.positive?

    @refusals -= 1
    @refused[conn] = true

    conn.on(:frame_received) do |frame|
      next unless frame[:type] == :headers && !sock.closed?

      conn.goaway(@error)
      close_socket(sock)
    end
  end

  def handle_stream(sock, conn, stream)
    return if @refused.key?(conn)

    super
  end
end
