# frozen_string_literal: true

require "spec_helper"

RSpec.describe Hurui::Mutator::Suggestion do
  it "generates operator-specific RSpec suggestions for built-in and unknown operators" do
    cmp_mut = Hurui::Mutation.new(
      id: 1, file_path: "app/models/order.rb", subject_name: "Order#total",
      operator: :comparison_operator, offset: 0, length: 2, replacement: ">",
      line: 12, end_line: 12, whole_body: false
    )
    out = described_class.for(cmp_mut)
    expect(out).to include("boundary-value test")
    expect(out).to include("`>`")
    expect(out).to include("Order#total")

    unknown_mut = cmp_mut.with(operator: :unregistered_op)
    expect(described_class.for(unknown_mut)).to include("unregistered_op")
  end
end
