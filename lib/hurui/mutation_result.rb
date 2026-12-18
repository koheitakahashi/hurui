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
  end
end
