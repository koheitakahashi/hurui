# frozen_string_literal: true

module Hurui
  module Source
    # Encoding-safe Ruby source reader and byte-offset splicing helper for mutations and diffs.
    #
    # @api private
    module Splice
      MAGIC_ENCODING_RE = /\A#.*(?:en)?coding\s*[:=]\s*([\w-]+)/i

      module_function

      def read_ruby_file(path)
        raw = File.binread(path)
        encoding = detect_magic_encoding(raw) || Encoding::UTF_8
        raw.force_encoding(encoding)
      end

      def detect_magic_encoding(raw)
        first_two = raw.byteslice(0, 512).to_s.lines.first(2)
        first_two.each do |line|
          next if line.start_with?("#!")

          match = MAGIC_ENCODING_RE.match(line.strip)
          next unless match

          return Encoding.find(match[1])
        rescue ArgumentError
          return nil
        end
        nil
      end

      def apply(source, offset, length, replacement)
        repl = replacement.encoding == source.encoding ? replacement : replacement.encode(source.encoding)
        out = String.new(capacity: source.bytesize - length + repl.bytesize, encoding: source.encoding)
        out << source.byteslice(0, offset)
        out << repl
        out << source.byteslice(offset + length, source.bytesize - offset - length)
        out
      end
    end
  end
end
