require "rails_helper"

RSpec.describe H5adFacetImporter do
  let(:source) { Source.create!(slug: "cxg", name: "CELLxGENE", logo: "cellxgene.svg") }
  let(:dataset) do
    Dataset.create!(
      source: source, collection_id: "c1", source_reference_id: "d1",
      source_url: "https://example.org/c1", explorer_url: "https://example.org/d1",
      cell_count: 1, parser_hash: "api-v1"
    )
  end
  let(:importer) { described_class.new }

  let!(:b_cell) { OntologyTerm.create!(identifier: "CL:0000236", name: "B cell") }
  let!(:human) { OntologyTerm.create!(identifier: "NCBITaxon:9606", name: "Homo sapiens") }
  let!(:mouse) { OntologyTerm.create!(identifier: "NCBITaxon:10090", name: "Mus musculus") }

  before { Dataset.skip_indexing = true }
  after { Dataset.skip_indexing = false }

  def h5ad_file(url = "https://example.org/#{SecureRandom.hex(4)}.h5ad")
    dataset.file_resources.create!(url: url, filetype: "h5ad")
  end

  def check_for(file, metadata, asap_id: rand(1_000_000))
    ComplianceCheck.create!(
      asap_id: asap_id, source_url: file.url, status: "completed", passed: true,
      checked_at: Time.current, file_resource: file, metadata: metadata
    )
  end

  def metadata(n_obs:, facets:)
    { "version" => 1, "format" => "h5ad", "n_obs" => n_obs, "facets" => facets }
  end

  it "replaces every facet category, emptying those the file does not carry" do
    dataset.organisms << Organism.create!(name: "Mus musculus", ontology_term: mouse)
    dataset.tissues << Tissue.create!(name: "api tissue")
    check_for(h5ad_file, metadata(n_obs: 900, facets: {
      "cell_type" => [{ "id" => "CL:0000236", "label" => "B cell", "n_cells" => 900 }],
      "organism" => [{ "id" => "NCBITaxon:9606", "label" => "Homo sapiens", "n_cells" => 900 }],
      "self_reported_ethnicity" => [{ "id" => "HANCESTRO:0005", "label" => "European", "n_cells" => 900 }]
    }))

    expect(importer.import_dataset(dataset)).to eq(:updated)

    dataset.reload
    expect(dataset.cell_types.pluck(:name)).to eq(["B cell"])
    expect(dataset.organisms.pluck(:name)).to eq(["Homo sapiens"])
    expect(dataset.tissues).to be_empty
    expect(dataset.cell_count).to eq(900)
    expect(dataset).to be_facets_from_h5ad
  end

  it "merges several h5ad files and sums cell counts" do
    check_for(h5ad_file, metadata(n_obs: 10, facets: {
      "cell_type" => [{ "id" => "CL:0000236", "label" => "B cell", "n_cells" => 10 }]
    }))
    check_for(h5ad_file, metadata(n_obs: 5, facets: {
      "cell_type" => [{ "id" => "CL:0000236", "label" => "B cell", "n_cells" => 5 }]
    }))

    importer.import_dataset(dataset)

    expect(dataset.reload.cell_count).to eq(15)
    count = Dataset.connection.select_value(
      "SELECT n_cells FROM cell_types_datasets WHERE dataset_id = #{Dataset.connection.quote(dataset.id)}"
    )
    expect(count).to eq(15)
  end

  it "waits while an h5ad file has no check yet" do
    check_for(h5ad_file, metadata(n_obs: 10, facets: {
      "cell_type" => [{ "id" => "CL:0000236", "label" => "B cell", "n_cells" => 10 }]
    }))
    h5ad_file

    expect(importer.import_dataset(dataset)).to eq(:pending)
    expect(dataset.reload.cell_types).to be_empty
  end

  it "keeps API facets when no check carries metadata" do
    check_for(h5ad_file, nil)

    expect(importer.import_dataset(dataset)).to eq(:without_metadata)
    expect(dataset.reload).to be_facets_from_api
  end

  it "uses the most recent check of a file" do
    file = h5ad_file
    old = check_for(file, metadata(n_obs: 1, facets: {
      "organism" => [{ "id" => "NCBITaxon:10090", "label" => "Mus musculus", "n_cells" => 1 }]
    }))
    old.update!(checked_at: 2.days.ago)
    check_for(file, metadata(n_obs: 1, facets: {
      "organism" => [{ "id" => "NCBITaxon:9606", "label" => "Homo sapiens", "n_cells" => 1 }]
    }))

    importer.import_dataset(dataset)

    expect(dataset.reload.organisms.pluck(:name)).to eq(["Homo sapiens"])
  end

  it "skips unchanged metadata and re-applies after the API rewrote the dataset" do
    check_for(h5ad_file, metadata(n_obs: 3, facets: {
      "cell_type" => [{ "id" => "CL:0000236", "label" => "B cell", "n_cells" => 3 }]
    }))
    expect(importer.import_dataset(dataset)).to eq(:updated)
    expect(importer.import_dataset(dataset.reload)).to eq(:unchanged)

    # A parser saw a changed API payload: new parser_hash, facets rewritten from the API.
    dataset.update!(parser_hash: "api-v2")
    expect(dataset).to be_facets_from_api
    expect(dataset.facet_metadata_digest).to be_nil

    expect(importer.import_dataset(dataset.reload)).to eq(:updated)
  end

  it "sticks to an unknown value from the file instead of the API value" do
    stage = OntologyTerm.create!(identifier: "HsapDv:0000087", name: "adult stage")
    dataset.developmental_stages << DevelopmentalStage.create!(name: "adult stage", ontology_term: stage)
    check_for(h5ad_file, metadata(n_obs: 4, facets: {
      "development_stage" => [{ "id" => "unknown", "label" => "unknown", "n_cells" => 4 }]
    }))

    importer.import_dataset(dataset)

    expect(dataset.reload.developmental_stages).to be_empty
    expect(dataset).to be_facets_from_h5ad
  end

  it "keeps the API facets when the file carries no facet column, and restores them if replaced" do
    dataset.tissues << Tissue.create!(name: "api tissue")
    check_for(h5ad_file, metadata(n_obs: 50, facets: {}))

    expect(importer.import_dataset(dataset)).to eq(:without_metadata)
    expect(dataset.reload.tissues.pluck(:name)).to eq(["api tissue"])
    expect(dataset).to be_facets_from_api

    # A dataset whose API facets were replaced earlier is sent back to the API parser.
    dataset.update!(facets_source: "h5ad", facet_metadata_digest: "old")
    expect(importer.import_dataset(dataset.reload)).to eq(:without_metadata)
    expect(dataset.reload).to be_facets_from_api
    expect(dataset.parser_hash).to eq("")
    expect(importer.restored).to eq(1)
  end
end
