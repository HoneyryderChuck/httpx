# frozen_string_literal: true

module HTTPX
  module Plugins
    module GRPC
      # Encapsulates call information
      class Call
        attr_writer :encoder, :decoder

        def initialize(response, request = nil)
          @response = response
          @request = request
          @encoder = @decoder = ->(z) { z }
          @consumed = false
          @grpc_response = nil
        end

        # sends +message+ in a bidirectional call (see InstanceMethods#execute); it can be called
        # from any thread or fiber.
        def <<(message)
          raise Error, "#{self.class} is not bidirectional" unless @request && @request.options.stream

          data = @encoder.call(message).b

          # messages are sent uncompressed (compressed flag is 0)
          @request << data.prepend([0, data.bytesize].pack("CL>"))

          self
        end

        # ends the request stream of a bidirectional call.
        def close
          raise Error, "#{self.class} is not bidirectional" unless @request && @request.options.stream

          @request.close
        end

        def inspect
          "#{self.class}(#{grpc_response})"
        end

        def to_s
          grpc_response.to_s
        end

        def metadata
          response.headers
        end

        def trailing_metadata
          return unless @consumed

          @response.trailing_metadata
        end

        private

        def grpc_response
          @grpc_response ||= if @response.respond_to?(:each)
            Enumerator.new do |y|
              Message.stream(@response).each do |message|
                y << @decoder.call(message)
              end
              @consumed = true
            end
          else
            @consumed = true
            @decoder.call(Message.unary(@response))
          end
        end

        def respond_to_missing?(meth, ...)
          grpc_response.respond_to?(meth, ...) || super
        end

        def method_missing(meth, ...)
          return grpc_response.__send__(meth, ...) if grpc_response.respond_to?(meth)

          super
        end
      end
    end
  end
end
