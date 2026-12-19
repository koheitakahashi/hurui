# frozen_string_literal: true

require "prism"

module Hurui
  module Source
    # Single-pass Prism AST visitor that extracts all method Subjects from a Ruby file,
    # skipping Sorbet `sig { ... }` blocks and `# hurui:disable` annotations.
    #
    # Supported disable annotations (also recognizes `evilution:disable` for migration):
    #   - `# hurui:disable` on the `def` line or above it (even above a Sorbet `sig { ... }` block)
    #   - `# hurui:disable comparison_operator, string_literal` (operator-scoped disable)
    #   - `# hurui:disable` ... `# hurui:enable` block regions
    #
    # @api private
    class SubjectExtractor
      VISIBILITY_METHODS = %i[public private protected module_function].freeze
      DISABLE_RE = /(?:hurui|evilution):disable(?::?\s+(.+))?/i
      ENABLE_RE = /(?:hurui|evilution):enable/i

      SNAKE_CASE_IDENTIFIER_RE = /\A[a-z][a-z0-9]*(?:_[a-z0-9]+)+\z/

      ExtractionResult = Data.define(:subjects, :disabled_count)

      def self.extract(file_path, source, source_index: nil, logger: nil)
        new(file_path, source, source_index: source_index, logger: logger).extract
      end

      def self.extract_with_stats(file_path, source, source_index: nil, logger: nil)
        new(file_path, source, source_index: source_index, logger: logger).extract_with_stats
      end

      def initialize(file_path, source, source_index: nil, logger: nil)
        @file_path = file_path
        @source = source
        @source_index = source_index || Index.new(source)
        @logger = logger
      end

      def extract
        extract_with_stats.subjects
      end

      def extract_with_stats
        parse_result = Prism.parse(@source)
        unless parse_result.success?
          first_error = parse_result.errors.first
          detail = first_error ? " at line #{first_error.location.start_line}: #{first_error.message}" : ""
          @logger&.warn("Syntax error in #{@file_path}#{detail}; skipping file.")
          return ExtractionResult.new(subjects: [], disabled_count: 0)
        end

        directives = parse_disable_directives(parse_result.comments)
        visitor = Visitor.new(@file_path, @source_index, directives)
        parse_result.value.accept(visitor)
        ExtractionResult.new(subjects: visitor.subjects, disabled_count: visitor.disabled_count)
      end

      private

      def parse_disable_directives(comments)
        directives = {}
        comments.each do |comment|
          text = comment.slice
          line = comment.location.start_line
          if (match = DISABLE_RE.match(text))
            ops = parse_operator_list(match[1], line: line)
            directives[line] = { action: :disable, operators: ops, inline: inline_comment?(line) } unless ops.nil?
          elsif ENABLE_RE.match?(text)
            directives[line] = { action: :enable }
          end
        end
        directives
      end

      def parse_operator_list(raw, line:)
        return :all if raw.nil?

        spec_part = raw.split(/(?:\A|\s+)--\s+/, 2).first.to_s.strip
        return :all if spec_part.empty?

        tokens = spec_part.split(/[,\s]+/).map(&:strip).reject(&:empty?)
        return :all if tokens.empty?

        known = Mutator.operator_names
        valid_ops, unknown_tokens = tokens.partition { |tok| known.include?(tok.to_sym) }
        return valid_ops.map(&:to_sym) if unknown_tokens.empty?

        if operator_list_intent?(spec_part, valid_ops, unknown_tokens, known)
          warn_unknown_disable_operators(unknown_tokens, known, line: line)
          return valid_ops.empty? ? nil : valid_ops.map(&:to_sym)
        end

        :all
      end

      def operator_list_intent?(spec_part, valid_ops, unknown_tokens, known)
        return true if spec_part.include?(",") || !valid_ops.empty?
        return true if unknown_tokens.any? { |tok| SNAKE_CASE_IDENTIFIER_RE.match?(tok) }

        unknown_tokens.any? { |tok| !suggest_operators(tok, known).empty? }
      end

      def warn_unknown_disable_operators(unknown_tokens, known, line:)
        details = unknown_tokens.map do |tok|
          suggestions = suggest_operators(tok, known)
          suggestions.empty? ? "'#{tok}'" : "'#{tok}' (did you mean: #{suggestions.join(", ")}?)"
        end
        @logger&.warn(
          "Unknown operator(s) in `# hurui:disable` at #{@file_path}:#{line}: #{details.join(", ")}. " \
          "Use `-- reason` for disable reasons."
        )
      end

      def suggest_operators(token, known)
        return [] unless defined?(DidYouMean::SpellChecker)

        DidYouMean::SpellChecker.new(dictionary: known.map(&:to_s)).correct(token).first(2)
      end

      def inline_comment?(line_num)
        line_text = @source.lines[line_num - 1].to_s
        !line_text.lstrip.start_with?("#")
      end

      class Visitor < Prism::Visitor
        attr_reader :subjects, :disabled_count

        def initialize(file_path, source_index, directives)
          super()
          @file_path = file_path
          @source_index = source_index
          @directives = directives
          @disabled_regions = build_disabled_regions(directives)
          @namespace_stack = []
          @nesting_stack = []
          @visibility_stack = [:public]
          @singleton_depth = 0
          @pending_abstract_sig = false
          @pending_disable_before_sig = nil
          @subjects = []
          @disabled_count = 0
        end

        def visit_class_node(node)
          name, absolute = constant_path_info(node.constant_path)
          with_scope(:class, name, absolute: absolute) { super }
        end

        def visit_module_node(node)
          name, absolute = constant_path_info(node.constant_path)
          with_scope(:module, name, absolute: absolute) { super }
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
          name, absolute = constant_path_info(node.target)
          if kind && name
            with_scope(kind, name, absolute: absolute) { visit(node.value.block) }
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
          return if handled_sorbet_sig?(node)
          return if handled_concern_class_methods?(node)
          return if handled_visibility_call?(node)
          return if dynamic_namespace_builder_kind(node)

          super
        end

        def visit_def_node(node)
          is_abstract = @pending_abstract_sig
          inherited_disable = @pending_disable_before_sig
          @pending_abstract_sig = false
          @pending_disable_before_sig = nil
          return if is_abstract

          start_line = node.location.start_line
          disabled = effective_disable_for(start_line, inherited_disable)
          if disabled == :all
            @disabled_count += 1
            return
          end

          return if node.receiver && !node.receiver.is_a?(Prism::SelfNode)

          @subjects << build_subject(node, start_line, Array(disabled))
        end

        private

        def handled_sorbet_sig?(node)
          return false unless node.name == :sig && !node.block.nil? && sorbet_sig_call?(node)

          @pending_abstract_sig = abstract_sig_block?(node.block)
          @pending_disable_before_sig = direct_disable_for_line(node.location.start_line)
          true
        end

        def handled_concern_class_methods?(node)
          return false unless node.receiver.nil? && node.name == :class_methods &&
                              node.arguments.nil? && !node.block.nil? &&
                              @nesting_stack.last&.first == :module

          with_scope(:module, "ClassMethods") { visit(node.block) }
          true
        end

        def handled_visibility_call?(node)
          return false unless node.receiver.nil?

          if node.name == :private_class_method && node.arguments
            args = node.arguments.arguments
            if args.length == 1 && args.first.is_a?(Prism::DefNode)
              before_count = @subjects.length
              visit(args.first)
              @subjects[before_count..].each { |subj| subj.update_visibility!(:private) }
            else
              update_existing_visibility(args, :private, singleton_only: true)
            end
            return true
          end

          return false unless VISIBILITY_METHODS.include?(node.name)

          if node.arguments.nil?
            @visibility_stack[-1] = node.name
          elsif node.arguments.arguments.length == 1 && node.arguments.arguments.first.is_a?(Prism::DefNode)
            visit_inline_visibility_def(node.name, node.arguments.arguments.first)
          else
            update_existing_visibility(node.arguments.arguments, node.name, singleton_only: @singleton_depth.positive?)
          end
          true
        end

        def visit_inline_visibility_def(vis, def_node)
          @visibility_stack.push(vis)
          begin
            visit(def_node)
          ensure
            @visibility_stack.pop
          end
        end

        def build_subject(node, start_line, disabled_operators)
          singleton = @singleton_depth.positive? || node.receiver.is_a?(Prism::SelfNode)
          visibility = node.receiver.is_a?(Prism::SelfNode) ? :public : @visibility_stack.last
          body = node.body
          has_rescue = body.is_a?(Prism::BeginNode) && (!body.rescue_clause.nil? || !body.ensure_clause.nil?)
          stmts_node = extract_statements_node(body)
          stmt_spans = stmts_node ? stmts_node.body.map { |stmt| [stmt.location.start_offset, stmt.location.end_offset] } : []
          body_start, body_end = body ? [body.location.start_offset, body.location.end_offset] : [nil, nil]

          lv_collector = LocalVarCollector.new
          body&.accept(lv_collector)

          ExtractedSubject.new(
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
            disabled_operators: disabled_operators,
            node: node
          )
        end

        def effective_disable_for(line, inherited_disable)
          candidates = [
            inherited_disable,
            direct_disable_for_line(line),
            region_disable_for_line(line)
          ].compact

          return nil if candidates.empty?
          return :all if candidates.include?(:all)

          candidates.flatten.uniq
        end

        def direct_disable_for_line(line)
          inline = @directives[line]
          return inline[:operators] if inline && inline[:action] == :disable

          above = @directives[line - 1]
          return above[:operators] if above && above[:action] == :disable && !above[:inline]

          nil
        end

        # Pairs each `# hurui:enable` only with its nearest preceding unpaired non-inline
        # `# hurui:disable`, leaving standalone `# hurui:disable` comments scoped to a single method.
        def build_disabled_regions(directives)
          regions = []
          pending_disables = []

          directives.keys.sort.each do |d_line|
            directive = directives[d_line]
            if directive[:action] == :disable && !directive[:inline]
              pending_disables << [d_line, directive[:operators]]
            elsif directive[:action] == :enable && !pending_disables.empty?
              start_line, ops = pending_disables.pop
              regions << [start_line..d_line, ops]
              pending_disables.clear
            end
          end

          regions
        end

        def region_disable_for_line(line)
          matched = @disabled_regions.select { |range, _| range.cover?(line) }.map(&:last)
          return nil if matched.empty?
          return :all if matched.include?(:all)

          matched.flatten.uniq
        end

        def with_scope(kind, name, absolute: false)
          return unless name

          prev_ns = @namespace_stack
          prev_nest = @nesting_stack
          if absolute
            @namespace_stack = [name]
            @nesting_stack = [[kind, "::#{name}"]]
          else
            @namespace_stack.push(name)
            @nesting_stack.push([kind, name])
          end
          @visibility_stack.push(:public)
          @pending_abstract_sig = false
          @pending_disable_before_sig = nil
          yield
        ensure
          @pending_abstract_sig = false
          @pending_disable_before_sig = nil
          @visibility_stack.pop
          if absolute
            @namespace_stack = prev_ns
            @nesting_stack = prev_nest
          else
            @nesting_stack.pop
            @namespace_stack.pop
          end
        end

        def sorbet_sig_call?(node)
          return true if node.receiver.nil?

          node.receiver.location.slice.end_with?("WithoutRuntime")
        end

        def abstract_sig_block?(block_node)
          block_node.location.slice.match?(/\babstract\b/)
        end

        def update_existing_visibility(args, visibility, singleton_only:)
          ns = @namespace_stack.join("::")
          names = args.filter_map do |arg|
            case arg
            when Prism::SymbolNode, Prism::StringNode then arg.unescaped
            end
          end
          return if names.empty?

          @subjects.each do |subj|
            next unless subj.namespace == ns && names.include?(subj.method_name)
            next unless subj.singleton? == singleton_only

            subj.update_visibility!(visibility)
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

          recv, = constant_path_info(node.receiver)
          return nil unless recv

          case [recv, node.name]
          when ["Class", :new], ["Struct", :new], ["Data", :define]
            :class
          when ["Module", :new]
            :module
          end
        end

        def constant_path_info(node)
          case node
          when Prism::ConstantReadNode
            [node.name.to_s, false]
          when Prism::ConstantPathNode
            if node.parent.nil?
              [node.name.to_s, true]
            else
              parent_name, parent_abs = constant_path_info(node.parent)
              return [nil, false] if parent_name.nil?

              ["#{parent_name}::#{node.name}", parent_abs]
            end
          else
            [nil, false]
          end
        end
      end

      class LocalVarCollector < Prism::Visitor
        attr_reader :writes, :reads

        def initialize
          super
          @writes = Hash.new { |hash, key| hash[key] = [] }
          @reads = Hash.new { |hash, key| hash[key] = [] }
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
end
