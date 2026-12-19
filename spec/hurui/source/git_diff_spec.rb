# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Hurui::Source::GitDiff do
  it "parses unified=0 diff hunks, skips deleted/spec files, and handles repo sub-prefixes" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app/models"))
      File.write(File.join(dir, "app/models/order.rb"), "line1\nline2\nline3\n")

      diff_text = <<~DIFF
        +++ b/pkg/app/models/order.rb
        @@ -1,0 +2,2 @@
        @@ -1,0 +4 @@
        +++ b/pkg/spec/models/order_spec.rb
        @@ -1,0 +1,5 @@
        +++ /dev/null
        @@ -1,3 +0,0 @@
      DIFF

      parsed = described_class.parse_diff(diff_text, work_dir: dir, repo_prefix: "pkg/")
      expect(parsed).to eq("app/models/order.rb" => [2..3, 4..4])

      expect { described_class.changed_lines("HEAD", root: dir) }
        .to raise_error(Hurui::GitError)
    end
  end
end
