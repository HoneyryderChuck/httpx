# frozen_string_literal: true

module HTTPX
  module Plugins
    # This plugin makes a session reuse the same selector across all fibers in a given thread.
    #
    # This enables integration with fiber scheduler implementations such as [async](https://github.com/async).
    #
    # Caveat: on rubies older than 3.2, reading a response from the +:stream+ plugin blocks the whole thread,
    # instead of only the reading fiber, while waiting for more data. This is a known issue, for which you're
    # recommended to upgrade your ruby.
    #
    # # https://gitlab.com/os85/httpx/wikis/Fiber-Concurrency
    #
    module FiberConcurrency
      def self.subplugins
        {
          h2c: FiberConcurrencyH2C,
          stream: FiberConcurrencyStream,
        }
      end

      module InstanceMethods
        private

        def send_request(request, *)
          request.set_context!

          super
        end

        def get_current_selector
          super(&nil) || begin
            return unless block_given?

            default = yield

            set_current_selector(default)

            default
          end
        end
      end

      module RequestMethods
        # the execution context (fiber) this request was sent on.
        attr_reader :context

        def initialize(*)
          super
          @context = nil
        end

        # sets the execution context for this request. the default is the current fiber.
        def set_context!
          @context ||= Fiber.current # rubocop:disable Naming/MemoizedInstanceVariableName
        end

        # checks whether the current execution context is the one where the request was created.
        def current_context?
          @context.equal?(Fiber.current)
        end

        def complete!(response = @response)
          @context = nil
          super
        end
      end

      module ConnectionMethods
        def current_context?
          @pending.any?(&:current_context?) || (
            @sibling && @sibling.pending.any?(&:current_context?)
          )
        end

        def initial_call
          return unless current_context?

          super
        end

        def call
          super

          return unless other_contexts?

          # @fiber-switch-guard
          # other fibers with requests on this connection may have been woken up by the same IO event, so yield to
          # them before this fiber waits on the socket again.
          begin
            sleep(0)
          rescue IOError => e
            # sockets closed by other fibers while yielding may raised here.
            on_io_error(e)
          end
        end

        def closed_for_select?
          # @fiber-switch-guard
          # a closed connection still holding requests will reconnect once the fiber closing its socket resumes.
          super && @pending.empty?
        end

        def on_io_error(e)
          return super unless e.is_a?(IOError) && e.message.include?("stream closed in another thread")

          # @fiber-switch-guard
          # sockets closed during fiber scheduler switches are raised in separate fibers than the fiber the
          # socket may be used in. this check verifies that this is actually about this socket.
          unless to_io.closed? && !backlog?
            call
            return
          end

          super
        end

        def on_connect_error(e)
          return super unless e.is_a?(IOError) && e.message.include?("stream closed in another thread")

          # @fiber-switch-guard
          # sockets closed during fiber scheduler switches are raised in separate fibers than the fiber the
          # socket may be used in. this check verifies that this is actually about this socket.
          unless to_io.closed? && !backlog?
            call
            return
          end

          super
        end

        def pending_count
          @pending.count(&:current_context?)
        end

        def interests
          idling if (@state == :closed) && !no_more_requests?

          super
        end

        private

        def handle_transition(nextstate)
          case nextstate
          when :inactive
            # @fiber-switch-guard
            # connections may have requests (pending or inflight) from other fibers.
            return if @state == :open && backlog?
          end
          super
        end

        def no_requests_to_handle?
          pending_count.zero? && @parser&.no_requests_to_handle?
        end

        # @fiber-switch-guard
        # pending requests from other fibers are still being waited for.
        def clear_pending_requests
          @pending.reject!(&:current_context?)
        end

        # checks whether the connection has any pending request (which the connection itself may
        # have stored, or it may be somewhere in the parser).
        def backlog?
          @pending.any? || @parser&.backlog? || @parser&.waiting_for_ping?
        end

        # whether there are requests from other fibers (pending or inflight) in the connection.
        def other_contexts?
          @pending.any? { |req| !req.current_context? } ||
            (@parser.respond_to?(:other_contexts?) && @parser.other_contexts?)
        end

        protected :no_requests_to_handle?, :backlog?
      end

      module HTTP1Methods
        def interests
          # @type ivar @request: fiberConcurrencyRequest?
          # @type ivar @requests: Array[fiberConcurrencyRequest]
          request = @request || @requests.first

          return unless request

          return unless request.current_context? || @requests.any?(&:current_context?) || @pending.any?(&:current_context?)

          super
        end

        def backlog?
          !no_more_requests?
        end

        def no_requests_to_handle?
          @requests.none?(&:current_context?)
        end

        def other_contexts?
          @requests.any? { |req| !req.current_context? }
        end
      end

      module HTTP2Methods
        def initialize(*)
          super
          @contexts = Hash.new { |hs, k| hs[k] = Set.new }
        end

        def other_contexts?
          @contexts.each_key.any? { |context| !context.equal?(Fiber.current) }
        end

        def interests
          if @connection.state == :connected && @handshake_completed && !@contexts.key?(Fiber.current)
            return @buffer.empty? ? :r : :rw if waiting_for_ping?

            return
          end

          super
        end

        def send(request, *)
          super.tap { add_to_context(request) if @streams.key?(request) }
        end

        def backlog?
          !no_more_requests?
        end

        def no_requests_to_handle?
          @streams.each_key.none?(&:current_context?)
        end

        private

        def on_close(_, error, _)
          # @type ivar @pending: Array[fiberConcurrencyRequest]
          if error == :http_1_1_required
            # remove all pending requests context
            @pending.each do |req|
              clear_from_context(req)
            end
          end

          super
        end

        def on_stream_close(_, request, error)
          clear_from_context(request) if error != :stream_closed && @streams.key?(request)

          super
        end

        def teardown(request = nil)
          super

          if request
            clear_from_context(request)
          else
            @contexts.clear
          end
        end

        def add_to_context(request)
          @contexts[request.context] << request
        end

        def clear_from_context(request)
          requests = @contexts[request.context]

          requests.delete(request)

          @contexts.delete(request.context) if requests.empty?
        end
      end

      module ResolverNativeMethods
        def initial_call
          return unless @queries.values.any?(&:current_context?) || @connections.any?(&:current_context?)

          super
        end

        def calculate_interests
          return if @queries.empty?

          return unless @queries.values.any?(&:current_context?) || @connections.any?(&:current_context?)

          super
        end

        def disconnect
          return unless @connections.all?(&:current_context?)

          super
        end

        def on_io_error(e)
          # TODO: return super if this is not stream clsed in another thread

          log { "IO Erroring: #{e.message}, current:#{@name}, queries:#{@queries.size}" }
          return unless @name

          super
        end
      end

      module ResolverSystemMethods
        def initial_call
          return unless current_context?

          super
        end

        def interests
          return unless current_context?

          super
        end

        private

        def current_context?
          # @type ivar @queries: Array[[ip_family, fiberConcurrencyConnection]]
          @queries.any? { |_, conn| conn.current_context? }
        end
      end

      module FiberConcurrencyH2C
        module HTTP2Methods
          def upgrade(request, *)
            @contexts[request.context] << request

            super
          end
        end
      end

      module FiberConcurrencyStream
        module StreamResponseMethods
          def close
            # @type ivar @request: fiberConcurrencyStreamRequest
            unless @request.current_context?
              @request.close

              return
            end

            super
          end
        end
      end
    end

    register_plugin :fiber_concurrency, FiberConcurrency
  end
end
