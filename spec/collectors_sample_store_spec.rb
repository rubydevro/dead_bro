# frozen_string_literal: true

require "spec_helper"

RSpec.describe DeadBro::Collectors::SampleStore do
  it "has no sample before the first one is saved" do
    expect(described_class.load("sample_store_spec_none")).to be_nil
  end

  it "gives back the last sample saved" do
    described_class.save("sample_store_spec", {"total" => 100})
    described_class.save("sample_store_spec", {"total" => 160})

    expect(described_class.load("sample_store_spec")).to eq("total" => 160)
  end

  # Puma's workers collect at about the same time. If they shared a sample,
  # each would measure the change since another one's.
  it "keeps each process's sample to itself, a forked one starting from its parent's", if: Process.respond_to?(:fork) do
    described_class.save("sample_store_spec", {"total" => 100})

    reader, writer = IO.pipe
    pid = fork do
      writer.write(described_class.load("sample_store_spec").inspect)
      described_class.save("sample_store_spec", {"total" => 140})
      writer.close
      exit!(0) # leave the parent's at_exit hooks (RSpec, SimpleCov) alone
    end
    writer.close
    Process.wait(pid)

    expect(reader.read).to eq({"total" => 100}.inspect)
    expect(described_class.load("sample_store_spec")).to eq("total" => 100)
  end
end
