# frozen_string_literal: true

module Hurui
  # Precomputed Pure-Ruby line index for a single source file.
  # Turns offset->line lookups into O(log L) binary search and computes
  # compact diffs in O(edited_lines) without materializing full-file strings.
  class SourceIndex
    attr_reader :source

    def initialize(source)
      @source = source
      @line_starts = build_line_starts(source)
    end

    # 1-based line number for a 0-based byte offset.
    def line_for_offset(offset)
      idx = @line_starts.bsearch_index { |start_offset| start_offset > offset }
      idx || @line_starts.length
    end

    # Returns [first_line, last_line] (1-based) for a byte edit span.
    def line_range(offset, length)
      first_line = line_for_offset(offset)
      end_offset = length.positive? ? offset + length - 1 : offset
      last_line = line_for_offset(end_offset)
      [first_line, last_line]
    end

    # Returns a human-readable "- original\n+ mutated" line diff in O(edited_lines).
    def splice_diff(offset, length, replacement)
      first_line, last_line = line_range(offset, length)
      region_start = @line_starts[first_line - 1]
      region_end = @line_starts[last_line] || @source.bytesize

      orig_region = @source.byteslice(region_start, region_end - region_start)
      rel_offset = offset - region_start
      mut_region = +""
      mut_region << orig_region.byteslice(0, rel_offset)
      mut_region << replacement
      mut_region << orig_region.byteslice(rel_offset + length, orig_region.bytesize - rel_offset - length)

      lines = []
      orig_region.each_line(chomp: true) { |line| lines << "- #{line}" }
      mut_region.each_line(chomp: true) { |line| lines << "+ #{line}" }
      lines.join("\n")
    end

    private

    def build_line_starts(src)
      starts = [0]
      pos = 0
      len = src.bytesize
      while (nl = src.byteindex("\n", pos))
        nxt = nl + 1
        starts << nxt if nxt < len
        pos = nxt
      end
      starts
    end
  end
end
