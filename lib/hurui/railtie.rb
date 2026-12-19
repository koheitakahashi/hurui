# frozen_string_literal: true

require "rails/railtie" unless defined?(Rails::Railtie)

module Hurui
  # Rails Railtie automatically exposing `bundle exec rake hurui` in Rails applications.
  # Loaded only when `Rails::Railtie` is already defined.
  #
  # @api public
  class Railtie < ::Rails::Railtie
    rake_tasks do
      require_relative "rake_task"
      Hurui::RakeTask.new(:hurui) unless ::Rake::Task.task_defined?(:hurui)
    end
  end
end
