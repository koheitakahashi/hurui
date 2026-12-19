# frozen_string_literal: true

module Hurui
  module Worker
    # Length-prefixed binary Marshal framing over Unix pipes.
    #
    # @api private
    module IPC
      class FrameError < Hurui::Error; end

      MAX_FRAME_BYTES = 64 * 1024 * 1024

      module_function

      def write_frame(io, obj)
        data = Marshal.dump(obj)
        raise FrameError, "IPC frame size #{data.bytesize} exceeds limit #{MAX_FRAME_BYTES}" if data.bytesize > MAX_FRAME_BYTES

        io.write([data.bytesize].pack("N"))
        io.write(data)
        io.flush
      end

      def read_frame(io, max_bytes: MAX_FRAME_BYTES)
        header = io.read(4)
        return nil if header.nil? || header.bytesize < 4

        len = header.unpack1("N")
        raise FrameError, "IPC frame size #{len} exceeds limit #{max_bytes}" if len > max_bytes

        payload = io.read(len)
        return nil if payload.nil? || payload.bytesize < len

        Marshal.load(payload) # rubocop:disable Security/MarshalLoad
      rescue ArgumentError, TypeError => error
        raise FrameError, "Corrupt IPC frame: #{error.message}"
      end
    end
  end
end
