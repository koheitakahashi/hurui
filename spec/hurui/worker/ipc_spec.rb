# frozen_string_literal: true

require "spec_helper"
require "stringio"

RSpec.describe Hurui::Worker::IPC do
  it "round-trips Ruby payloads over length-prefixed Marshal frames" do
    buffer = StringIO.new
    buffer.binmode
    payload = { status: :killed, items: [1, 2, 3] }

    described_class.write_frame(buffer, payload)
    buffer.rewind
    expect(described_class.read_frame(buffer)).to eq(payload)
    expect(described_class.read_frame(buffer)).to be_nil
  end

  it "rejects oversized or corrupt frames with FrameError" do
    oversized = StringIO.new([described_class::MAX_FRAME_BYTES + 1].pack("N"))
    expect { described_class.read_frame(oversized) }.to raise_error(described_class::FrameError, /exceeds limit/)

    corrupt_body = "not valid marshal"
    corrupt = StringIO.new([corrupt_body.bytesize].pack("N") + corrupt_body)
    expect { described_class.read_frame(corrupt) }.to raise_error(described_class::FrameError, /Corrupt IPC frame/)

    truncated = StringIO.new("#{[100].pack("N")}short")
    expect(described_class.read_frame(truncated)).to be_nil
  end
end
