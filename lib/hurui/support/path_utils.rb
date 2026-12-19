# frozen_string_literal: true

module Hurui
  module Support
    # Shared path normalization and root-relative resolution helpers.
    #
    # @api private
    module PathUtils
      module_function

      def normalize(path)
        path.to_s.delete_prefix("./")
      end

      def resolve_in_root(path, root: nil)
        return path if root.nil? || path.nil? || File.absolute_path?(path)

        File.join(root, path)
      end

      def relative_to_root(path, root: nil)
        return normalize(path) if root.nil?

        prefix = "#{root.chomp("/")}/"
        normalize(path.to_s.delete_prefix(prefix))
      end
    end
  end
end
