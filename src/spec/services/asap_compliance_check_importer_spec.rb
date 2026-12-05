require "rails_helper"

RSpec.describe AsapComplianceCheckImporter do
  let(:source) { Source.create!(slug: "asap", name: "ASAP", logo: "asap.svg") }
  let(:dataset) do
    Dataset.create!(
      source: source, collection_id: "p1", source_reference_id: "ASAP1",
      source_url: "https://asap.epfl.ch/projects/p1", explorer_url: "https://asap.epfl.ch/projects/p1",
      cell_count: 1, parser_hash: "api-v1"
    )
  end
  let(:file) do
    dataset.file_resources.create!(url: "https://asap.epfl.ch/projects/p1/get_file?filename=parsing/output.h5ad", filetype: "h5ad")
  end
  let(:importer) { described_class.new(dry_run: false) }

  before { Dataset.skip_indexing = true }
  after { Dataset.skip_indexing = false }

  def payload(id, filename, checked_at, metadata: nil)
    {
      "id" => id, "source_url" => "https://asap.epfl.ch/projects/p1/get_file?filename=#{filename}",
      "status" => "completed", "passed" => false, "checked_at" => checked_at, "metadata" => metadata
    }
  end

  # An ASAP project file is looked up under several URL spellings, each with its own check.
  it "keeps the most recent check linked whatever the import order" do
    new_check = payload(2, "parsing/output.h5ad", "2026-12-03T18:13:51Z", metadata: { "facets" => {} })
    old_check = payload(1, "parsing%2Foutput.loom", "2026-08-29T14:49:26Z")

    importer.upsert_payload(new_check, file_resource: file)
    importer.upsert_payload(old_check, file_resource: file)

    expect(file.compliance_checks.reload.pluck(:asap_id)).to eq([2])
    expect(ComplianceCheck.find_by(asap_id: 1).file_resource_id).to be_nil
  end

  it "moves the link to a newer check" do
    importer.upsert_payload(payload(1, "parsing%2Foutput.loom", "2026-08-29T14:49:26Z"), file_resource: file)
    importer.upsert_payload(payload(2, "parsing/output.h5ad", "2026-12-03T18:13:51Z"), file_resource: file)

    expect(file.compliance_checks.reload.pluck(:asap_id)).to eq([2])
  end
end
