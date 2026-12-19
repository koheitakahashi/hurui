# frozen_string_literal: true

module Hurui
  module Support
    # Lightweight diagnostic logger writing warnings and debug messages to stderr.
    #
    # @api private
    class Logger
      attr_reader :io

      def initialize(io: $stderr, debug: false, quiet: false)
        @io = io
        @debug = debug
        @quiet = quiet
      end

      def debug? = @debug
      def quiet? = @quiet

      def warn(message)
        return if @quiet || @io.nil?

        @io.puts("[hurui] Warning: #{message}")
      rescue IOError
        nil
      end

      def debug(message)
        return unless @debug && @io

        @io.puts("[hurui:debug] #{message}")
      rescue IOError
        nil
      end
    end
  end
end
