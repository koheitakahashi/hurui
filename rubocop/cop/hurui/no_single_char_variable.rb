# frozen_string_literal: true

module RuboCop
  module Cop
    module Hurui
      # Forbids single-character variable names (except the `_` discard placeholder)
      # so code stays self-documenting without inline explanatory comments.
      class NoSingleCharVariable < Base
        MSG = "Avoid single-character variable name `%<name>s`; use a descriptive name."

        def on_lvasgn(node)
          check_name(node, node.name)
        end

        def on_ivasgn(node)
          check_name(node, node.name)
        end

        def on_ivar(node)
          check_name(node, node.name)
        end

        def on_cvasgn(node)
          check_name(node, node.name)
        end

        def on_cvar(node)
          check_name(node, node.name)
        end

        def on_arg(node)
          check_name(node, node.name)
        end
        alias on_optarg on_arg
        alias on_restarg on_arg
        alias on_kwarg on_arg
        alias on_kwoptarg on_arg
        alias on_kwrestarg on_arg
        alias on_blockarg on_arg
        alias on_shadowarg on_arg

        private

        def check_name(node, raw_name)
          return if raw_name.nil?

          stripped = raw_name.to_s.delete_prefix("@@").delete_prefix("@")
          return unless stripped.length == 1 && stripped != "_"

          add_offense(node, message: format(MSG, name: raw_name))
        end
      end
    end
  end
end
