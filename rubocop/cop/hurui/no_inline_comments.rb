# frozen_string_literal: true

module RuboCop
  module Cop
    module Hurui
      # Forbids inline code comments, allowing only:
      #   - Shebang (`#!`) and Ruby magic comments (`frozen_string_literal`, `encoding`, `typed`, etc.)
      #   - RuboCop directives (`rubocop:disable`, `rubocop:enable`, `rubocop:todo`)
      #   - YARD / RubyDoc documentation comments immediately preceding a class, module, method, or constant definition
      class NoInlineComments < Base
        MSG = "Remove inline code comment; only YARD/RubyDoc documentation comments and rubocop/magic directives are allowed."

        MAGIC_COMMENT_PATTERN = /\A#\s*(?:frozen_string_literal|encoding|coding|typed|warn_indent|shareable_constant_value)\s*:/i
        EMACS_MAGIC_PATTERN = /\A#\s*-\*-.*-\*-/
        RUBOCOP_DIRECTIVE_PATTERN = /\A#\s*rubocop:(?:disable|enable|todo)\b/
        DOC_TARGET_TYPES = %i[class module def defs casgn].freeze

        def on_new_investigation
          return if processed_source.comments.empty?

          allowed_doc_lines = collect_allowed_doc_lines

          processed_source.comments.each do |comment|
            next if allowed_comment?(comment, allowed_doc_lines)

            add_offense(comment)
          end
        end

        private

        def allowed_comment?(comment, allowed_doc_lines)
          text = comment.text
          line = comment.loc.line

          return true if line == 1 && text.start_with?("#!")
          return true if magic_comment?(text)
          return true if rubocop_directive?(text)

          allowed_doc_lines.include?(line)
        end

        def magic_comment?(text)
          MAGIC_COMMENT_PATTERN.match?(text) || EMACS_MAGIC_PATTERN.match?(text)
        end

        def rubocop_directive?(text)
          RUBOCOP_DIRECTIVE_PATTERN.match?(text)
        end

        def collect_allowed_doc_lines
          standalone_comment_lines = Set.new
          processed_source.comments.each do |comment|
            line = comment.loc.line
            source_line = processed_source.lines[line - 1]
            next unless source_line&.lstrip&.start_with?("#")
            next if magic_comment?(comment.text) || rubocop_directive?(comment.text)

            standalone_comment_lines.add(line)
          end

          doc_target_lines = collect_doc_target_lines(processed_source.ast)
          allowed = Set.new

          doc_target_lines.each do |target_line|
            cursor = target_line - 1
            while standalone_comment_lines.include?(cursor)
              allowed.add(cursor)
              cursor -= 1
            end
          end

          allowed
        end

        def collect_doc_target_lines(ast)
          lines = Set.new
          return lines unless ast

          ast.each_node(*DOC_TARGET_TYPES) do |node|
            lines.add(node.first_line)
          end
          lines
        end
      end
    end
  end
end
