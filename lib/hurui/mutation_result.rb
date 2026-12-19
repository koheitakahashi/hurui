# frozen_string_literal: true

module Hurui
  # Outcome of executing a single mutation.
  #
  # @api public
  MutationResult = Data.define(
    :mutation,
    :status,
    :duration,
    :killing_test,
    :examples_run,
    :error_message,
    :implied_by
  ) do
    def initialize(
      mutation:,
      status:,
      duration: 0.0,
      killing_test: nil,
      examples_run: 0,
      error_message: nil,
      implied_by: nil
    )
      super
    end

    def killed? = status == :killed
    def survived? = status == :survived
    def uncovered? = status == :uncovered
    def timeout? = status == :timeout
    def error? = status == :error
    def unresolved? = status == :unresolved

    def to_h
      {
        id: mutation.id,
        subject: mutation.subject_name,
        operator: mutation.operator,
        file: mutation.file_path,
        line: mutation.line,
        end_line: mutation.end_line,
        status: status,
        duration: duration,
        killing_test: killing_test,
        examples_run: examples_run,
        error_message: error_message,
        implied_by: implied_by
      }
    end
  end
end
