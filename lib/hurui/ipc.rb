# frozen_string_literal: true

module Hurui
  # Length-prefixed binary Marshal framing over Unix pipes.
  #
  # @api private
  module IPC
    module_function

    def write_frame(io, obj)
      data = Marshal.dump(obj)
      io.write([data.bytesize].pack("N"))
      io.write(data)
      io.flush
    end

    def read_frame(io)
      header = io.read(4)
      return nil if header.nil? || header.bytesize < 4

      len = header.unpack1("N")
      payload = io.read(len)
      return nil if payload.nil? || payload.bytesize < len

      Marshal.load(payload) # rubocop:disable Security/MarshalLoad
    end
  end
end
