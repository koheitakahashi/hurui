# frozen_string_literal: true

require "spec_helper"
require "rubocop"
require_relative "../rubocop/cop/hurui/no_single_char_variable"
require_relative "../rubocop/cop/hurui/no_inline_comments"

RSpec.describe "Custom Hurui RuboCop Cops" do
  def inspect_source(cop_class, source)
    processed = RuboCop::ProcessedSource.new(source, 3.3)
    cop = cop_class.new(RuboCop::Config.new)
    commissioner = RuboCop::Cop::Commissioner.new([cop], [], raise_error: true)
    commissioner.investigate(processed).offenses
  end

  describe RuboCop::Cop::Hurui::NoSingleCharVariable do
    it "flags single-character local, instance, class, rescue, and parameter variable names" do
      offenses = inspect_source(described_class, <<~RUBY)
        class Sample
          def compute(x)
            @m = x
            @@c = 1
            y = [1, 2].map { |n| n + @m }
            y
          rescue StandardError => e
            e.message
          end
        end
      RUBY

      messages = offenses.map(&:message)
      expect(messages.any? { |msg| msg.include?("`x`") }).to be(true)
      expect(messages.any? { |msg| msg.include?("`@m`") }).to be(true)
      expect(messages.any? { |msg| msg.include?("`@@c`") }).to be(true)
      expect(messages.any? { |msg| msg.include?("`y`") }).to be(true)
      expect(messages.any? { |msg| msg.include?("`n`") }).to be(true)
      expect(messages.any? { |msg| msg.include?("`e`") }).to be(true)
    end

    it "allows descriptive variable names and the `_` discard placeholder" do
      offenses = inspect_source(described_class, <<~RUBY)
        class Sample
          def compute(value)
            @mutator = value
            first, _ = [value, 2]
            [first].map { |item| item + @mutator }
          end
        end
      RUBY

      expect(offenses).to be_empty
    end
  end

  describe RuboCop::Cop::Hurui::NoInlineComments do
    it "allows magic comments, shebang, rubocop directives, and YARD/RubyDoc doc comments" do
      offenses = inspect_source(described_class, <<~RUBY)
        #!/usr/bin/env ruby
        # frozen_string_literal: true

        # Top-level module documentation.
        module Sample
          # Constant documentation.
          LIMIT = 10

          # Computes doubled value.
          # @param value [Integer]
          # @return [Integer]
          def compute(value)
            eval("1 + 1") # rubocop:disable Security/Eval
            value * 2
          end
        end
      RUBY

      expect(offenses).to be_empty
    end

    it "flags inline comments inside methods and trailing comments on code lines" do
      offenses = inspect_source(described_class, <<~RUBY)
        # frozen_string_literal: true

        class Sample
          def compute(value)
            # Inline explanation comment
            result = value * 2 # trailing comment
            result
          end
        end
      RUBY

      expect(offenses.length).to eq(2)
      expect(offenses.map(&:line)).to eq([5, 6])
    end
  end
end
