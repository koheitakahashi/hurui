# frozen_string_literal: true

module Hurui
  # Lightweight, Marshal-friendly mutation descriptor.
  # Never materializes mutated_source unless explicitly requested.
  Mutation = Data.define(
    :id,
    :file_path,
    :subject_name,
    :operator,
    :offset,
    :length,
    :replacement,
    :line,
    :end_line,
    :whole_body
  ) do
    def apply_to(source)
      out = String.new(capacity: source.bytesize - length + replacement.bytesize, encoding: source.encoding)
      out << source.byteslice(0, offset)
      out << replacement
      out << source.byteslice(offset + length, source.bytesize - offset - length)
      out
    end

    def diff(source_index)
      source_index.splice_diff(offset, length, replacement)
    end

    def location
      line == end_line ? "#{file_path}:#{line}" : "#{file_path}:#{line}-#{end_line}"
    end
  end
end
