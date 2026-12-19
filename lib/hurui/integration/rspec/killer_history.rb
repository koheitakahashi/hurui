# frozen_string_literal: true

module Hurui
  module Integration
    class Rspec < Base
      # Tracks recent killing examples per line and per subject to prioritize
      # likely killers before slower or unrelated examples.
      #
      # @api private
      class KillerHistory
        MAX_ENTRIES = 5
        EMPTY_LIST = [].freeze

        def initialize
          @subject_history = Hash.new { |hash, key| hash[key] = [] }
          @line_history = Hash.new { |hash, key| hash[key] = [] }
        end

        def clear
          @subject_history.clear
          @line_history.clear
        end

        def record(subject_name, line, example_idx)
          push_entry(@line_history[[subject_name, line]], example_idx)
          push_entry(@subject_history[subject_name], example_idx)
        end

        def order(indices, subject_name, line, durations)
          return indices if indices.length <= 1

          line_killers = @line_history.fetch([subject_name, line], EMPTY_LIST)
          subj_killers = @subject_history.fetch(subject_name, EMPTY_LIST)
          return indices.sort_by { |idx| durations[idx] || 0.0 } if line_killers.empty? && subj_killers.empty?

          killer_rank = build_rank(line_killers, subj_killers)
          indices.sort_by do |idx|
            rank = killer_rank[idx]
            [rank ? 0 : 1, rank || 0, durations[idx] || 0.0]
          end
        end

        private

        def build_rank(line_killers, subj_killers)
          killer_rank = {}
          rank_val = 0
          (line_killers + subj_killers).each do |idx|
            next if killer_rank.key?(idx)

            killer_rank[idx] = rank_val
            rank_val += 1
          end
          killer_rank
        end

        def push_entry(list, example_idx)
          list.delete(example_idx)
          list.unshift(example_idx)
          list.pop if list.length > MAX_ENTRIES
        end
      end
    end
  end
end
