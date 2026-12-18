# frozen_string_literal: true

module Hurui
  class Mutator
    # Public context passed to custom mutation operators registered via {Hurui.register_operator}.
    #
    # @api public
    class Context
      attr_reader :subject, :source, :operator

      def initialize(mutator:, subject:, source:, operator:)
        @mutator = mutator
        @subject = subject
        @source = source
        @operator = operator
      end

      # Emits a mutation using raw byte offsets.
      def emit(offset:, length:, replacement:, whole_body: false, operator: @operator)
        @mutator.emit(
          operator: operator,
          offset: offset,
          length: length,
          replacement: replacement,
          whole_body: whole_body
        )
      end

      # Emits a mutation replacing an entire Prism AST node.
      def emit_node(node, replacement, whole_body: false, operator: @operator)
        emit_location(node.location, replacement, whole_body: whole_body, operator: operator)
      end

      # Emits a mutation replacing a Prism::Location span.
      def emit_location(location, replacement, whole_body: false, operator: @operator)
        emit(
          operator: operator,
          offset: location.start_offset,
          length: location.length,
          replacement: replacement,
          whole_body: whole_body
        )
      end
    end
  end
end
