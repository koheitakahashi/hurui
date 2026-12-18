# frozen_string_literal: true

require "prism"

module Hurui
  # Single-pass Prism AST visitor that extracts all method Subjects from a Ruby file,
  # skipping Sorbet `sig { ... }` blocks and `# hurui:disable` annotations.
  class SubjectExtractor
    VISIBILITY_METHODS = %i[public private protected module_function].freeze

    def self.extract(file_path, source, source_index: nil)
      new(file_path, source, source_index: source_index).extract
    end

    def initialize(file_path, source, source_index: nil)
      @file_path = file_path
      @source = source
      @source_index = source_index || SourceIndex.new(source)
    end

    def extract
      parse_result = Prism.parse(@source)
      return [] unless parse_result.success?

      disabled_lines = collect_disabled_lines(parse_result.comments)
      visitor = Visitor.new(@file_path, @source_index, disabled_lines)
      parse_result.value.accept(visitor)
      visitor.subjects
    end

    private

    # Supports `# hurui:disable` (and `# evilution:disable` for migration ease)
    # inline on a `def` line or immediately above it.
    def collect_disabled_lines(comments)
      lines = {}
      comments.each do |comment|
        text = comment.slice
        next unless text.include?("hurui:disable") || text.include?("evilution:disable")

        line = comment.location.start_line
        lines[line] = true
        lines[line + 1] = true
      end
      lines
    end

    class Visitor < Prism::Visitor
      attr_reader :subjects

      def initialize(file_path, source_index, disabled_lines)
        super()
        @file_path = file_path
        @source_index = source_index
        @disabled_lines = disabled_lines
        @namespace_stack = []
        @nesting_stack = []
        @visibility_stack = [:public]
        @singleton_depth = 0
        @pending_abstract_sig = false
        @subjects = []
      end

      def visit_class_node(node)
        name = constant_path_name(node.constant_path)
        with_scope(:class, name) { super }
      end

      def visit_module_node(node)
        name = constant_path_name(node.constant_path)
        with_scope(:module, name) { super }
      end

      def visit_constant_write_node(node)
        kind = dynamic_namespace_builder_kind(node.value)
        if kind
          with_scope(kind, node.name.to_s) { visit(node.value.block) }
          return
        end

        super
      end

      def visit_constant_path_write_node(node)
        kind = dynamic_namespace_builder_kind(node.value)
        name = constant_path_name(node.target)
        if kind && name
          with_scope(kind, name) { visit(node.value.block) }
          return
        end

        super
      end

      def visit_singleton_class_node(node)
        return unless node.expression.is_a?(Prism::SelfNode)

        @singleton_depth += 1
        @visibility_stack.push(:public)
        begin
          super
        ensure
          @visibility_stack.pop
          @singleton_depth -= 1
        end
      end

      def visit_call_node(node)
        # Skip Sorbet `sig { ... }` / `sig(:final) { ... }` / `T::Sig::WithoutRuntime.sig { ... }` blocks.
        if node.name == :sig && !node.block.nil? && sorbet_sig_call?(node)
          @pending_abstract_sig = abstract_sig_block?(node.block)
          return
        end

        # Handle ActiveSupport::Concern `class_methods do ... end` blocks, which define
        # methods on the enclosing module's `::ClassMethods` submodule.
        if node.receiver.nil? && node.name == :class_methods && node.arguments.nil? && !node.block.nil? &&
           @nesting_stack.last&.first == :module
          with_scope(:module, "ClassMethods") { visit(node.block) }
          return
        end

        if node.receiver.nil? && VISIBILITY_METHODS.include?(node.name)
          if node.arguments.nil?
            @visibility_stack[-1] = node.name
            return
          elsif node.arguments.arguments.length == 1 && node.arguments.arguments.first.is_a?(Prism::DefNode)
            @visibility_stack.push(node.name)
            begin
              visit(node.arguments.arguments.first)
            ensure
              @visibility_stack.pop
            end
            return
          elsif node.name == :module_function
            # Handle `module_function :foo, :bar` after defs in the current module
            mark_module_function_symbols(node.arguments.arguments)
            return
          end
        end

        # Skip anonymous `Class.new`, `Module.new`, `Struct.new`, and `Data.define` blocks
        # that are not directly assigned to a constant, so their methods are not falsely
        # attributed to the enclosing class or module.
        return if dynamic_namespace_builder_kind(node)

        super
      end

      def visit_def_node(node)
        is_abstract = @pending_abstract_sig
        @pending_abstract_sig = false
        return if is_abstract

        start_line = node.location.start_line
        return if @disabled_lines[start_line]
        return if node.receiver && !node.receiver.is_a?(Prism::SelfNode)

        singleton = @singleton_depth.positive? || node.receiver.is_a?(Prism::SelfNode)
        visibility = node.receiver.is_a?(Prism::SelfNode) ? :public : @visibility_stack.last
        body = node.body

        has_rescue = body.is_a?(Prism::BeginNode) && (!body.rescue_clause.nil? || !body.ensure_clause.nil?)
        stmts_node = extract_statements_node(body)
        stmt_spans = if stmts_node
                       stmts_node.body.map { |s| [s.location.start_offset, s.location.end_offset] }
                     else
                       []
                     end

        body_start, body_end = if body
                                 [body.location.start_offset, body.location.end_offset]
                               else
                                 [nil, nil]
                               end

        lv_collector = LocalVarCollector.new
        body&.accept(lv_collector)

        @subjects << Subject.new(
          file_path: @file_path,
          namespace: @namespace_stack.join("::"),
          lexical_nesting: @nesting_stack.dup,
          method_name: node.name.to_s,
          singleton: singleton,
          visibility: visibility,
          start_offset: node.location.start_offset,
          end_offset: node.location.end_offset,
          body_start_offset: body_start,
          body_end_offset: body_end,
          start_line: start_line,
          end_line: node.location.end_line,
          statement_spans: stmt_spans,
          local_var_writes: lv_collector.writes,
          local_var_reads: lv_collector.reads,
          endless: !node.equal_loc.nil?,
          has_rescue: has_rescue,
          node: node
        )
      end

      private

      def with_scope(kind, name)
        return unless name

        @namespace_stack.push(name)
        @nesting_stack.push([kind, name])
        @visibility_stack.push(:public)
        @pending_abstract_sig = false
        yield
      ensure
        @pending_abstract_sig = false
        @visibility_stack.pop
        @nesting_stack.pop
        @namespace_stack.pop
      end

      def sorbet_sig_call?(node)
        return true if node.receiver.nil?

        node.receiver.location.slice.end_with?("WithoutRuntime")
      end

      def abstract_sig_block?(block_node)
        block_node.location.slice.match?(/\babstract\b/)
      end

      def mark_module_function_symbols(args)
        ns = @namespace_stack.join("::")
        names = args.filter_map do |arg|
          case arg
          when Prism::SymbolNode, Prism::StringNode then arg.unescaped
          end
        end
        return if names.empty?

        @subjects.each do |s|
          next unless !s.singleton? && s.namespace == ns && names.include?(s.method_name)

          s.instance_variable_set(:@visibility, :module_function)
        end
      end

      def extract_statements_node(body)
        return nil unless body
        return body if body.is_a?(Prism::StatementsNode)
        return body.statements if body.is_a?(Prism::BeginNode) && !body.rescue_clause && !body.ensure_clause

        nil
      end

      def dynamic_namespace_builder_kind(node)
        return nil unless node.is_a?(Prism::CallNode) && !node.block.nil?

        recv = constant_path_name(node.receiver)
        return nil unless recv

        case [recv, node.name]
        when ["Class", :new], ["Struct", :new], ["Data", :define]
          :class
        when ["Module", :new]
          :module
        end
      end

      def constant_path_name(node)
        case node
        when Prism::ConstantReadNode
          node.name.to_s
        when Prism::ConstantPathNode
          parent = node.parent ? constant_path_name(node.parent) : ""
          return nil if node.parent && parent.nil?

          parent.empty? ? node.name.to_s : "#{parent}::#{node.name}"
        end
      end
    end

    class LocalVarCollector < Prism::Visitor
      attr_reader :writes, :reads

      def initialize
        super
        @writes = Hash.new { |h, k| h[k] = [] }
        @reads = Hash.new { |h, k| h[k] = [] }
      end

      def visit_local_variable_write_node(node)
        @writes[node.name] << [node.location.start_offset, node.location.end_offset]
        super
      end

      def visit_local_variable_or_write_node(node)
        @writes[node.name] << [node.location.start_offset, node.location.end_offset]
        super
      end

      def visit_local_variable_and_write_node(node)
        @writes[node.name] << [node.location.start_offset, node.location.end_offset]
        super
      end

      def visit_local_variable_operator_write_node(node)
        @writes[node.name] << [node.location.start_offset, node.location.end_offset]
        super
      end

      def visit_local_variable_target_node(node)
        @writes[node.name] << [node.location.start_offset, node.location.end_offset]
        super
      end

      def visit_local_variable_read_node(node)
        @reads[node.name] << [node.location.start_offset, node.location.end_offset]
        super
      end
    end
  end
end
