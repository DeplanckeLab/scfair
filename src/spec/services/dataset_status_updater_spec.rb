require "rails_helper"

RSpec.describe DatasetStatusUpdater do
  let(:source) { Source.create!(slug: "cxg", name: "CELLxGENE", logo: "cellxgene.svg") }
  let(:dataset) do
    Dataset.create!(
      source: source, collection_id: "c1", source_reference_id: "d1", parser_hash: "h",
      source_url: "https://example.org/c1", explorer_url: "https://example.org/d1"
    )
  end
  let(:updater) { described_class.new }

  before { Dataset.skip_indexing = true }
  after { Dataset.skip_indexing = false }

  def file(filetype = "h5ad")
    dataset.file_resources.create!(url: "https://example.org/#{SecureRandom.hex(4)}.#{filetype}", filetype: filetype)
  end

  def check(file_resource, status:, passed: nil, checked_at: Time.current)
    ComplianceCheck.create!(asap_id: rand(1_000_000), source_url: file_resource.url, status: status,
                            passed: passed, checked_at: checked_at, file_resource: file_resource)
  end

  it "is unverifiable without an h5ad file" do
    file("rds")
    expect(updater.status_for(dataset)).to eq("unverifiable")
  end

  it "is processing while ASAP has not checked the file" do
    file
    expect(updater.status_for(dataset)).to eq("processing")
  end

  it "is completed once ASAP finished a check, whether it passed or not" do
    check(file, status: "completed", passed: false)
    file
    expect(updater.status_for(dataset)).to eq("completed")
  end

  it "is failed when ASAP could not validate any file" do
    check(file, status: "failed")
    check(file, status: "failed")
    expect(updater.status_for(dataset)).to eq("failed")
  end

  it "uses the latest check of a file" do
    f = file
    check(f, status: "failed", checked_at: 2.days.ago)
    check(f, status: "completed", passed: true)
    expect(updater.status_for(dataset)).to eq("completed")
  end

  it "saves the new status" do
    check(file, status: "completed", passed: true)
    updater.perform
    expect(dataset.reload).to be_completed
  end
end
