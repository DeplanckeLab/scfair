require "rails_helper"

RSpec.describe DatasetFacetAssigner do
  let(:source) { Source.create!(slug: "cxg", name: "CELLxGENE", logo: "cellxgene.svg") }
  let(:dataset) do
    Dataset.create!(
      source: source, collection_id: "c1", source_reference_id: "d1",
      source_url: "https://example.org/c1", explorer_url: "https://example.org/d1", parser_hash: "h"
    )
  end
  let(:assigner) { described_class.new(dataset) }

  def term(identifier, name)
    OntologyTerm.create!(identifier: identifier, name: name)
  end

  def n_cells(table, item_column, item_id)
    Dataset.connection.select_value(
      "SELECT n_cells FROM #{table} WHERE dataset_id = #{Dataset.connection.quote(dataset.id)} AND #{item_column} = #{Dataset.connection.quote(item_id)}"
    )
  end

  before { Dataset.skip_indexing = true }
  after { Dataset.skip_indexing = false }

  it "links ontology terms, using the ontology name, and stores cell counts" do
    term("CL:0000236", "B cell")
    term("CL:0000084", "T cell")

    assigner.assign(CellType => [
      { id: "CL:0000236", label: "B-cell (author label)", n_cells: 812 },
      { id: "CL:0000084", label: "T cell", n_cells: 100 }
    ])

    expect(dataset.cell_types.pluck(:name)).to contain_exactly("B cell", "T cell")
    b_cell = CellType.find_by(name: "B cell")
    expect(n_cells("cell_types_datasets", "cell_type_id", b_cell.id)).to eq(812)
  end

  it "sums the cell counts of entries mapping to the same term" do
    term("UBERON:0002048", "lung")

    assigner.assign(Tissue => [
      { id: "UBERON:0002048", label: "lung", n_cells: 10 },
      { id: "UBERON:0002048", label: "Lung", n_cells: 5 }
    ])

    tissue = dataset.tissues.sole
    expect(n_cells("datasets_tissues", "tissue_id", tissue.id)).to eq(15)
  end

  it "replaces previous values of the category and keeps other categories" do
    term("CL:0000236", "B cell")
    term("CL:0000084", "T cell")
    term("UBERON:0002048", "lung")
    assigner.assign(CellType => [{ id: "CL:0000236", label: "B cell", n_cells: 1 }],
                    Tissue => [{ id: "UBERON:0002048", label: "lung", n_cells: 1 }])

    described_class.new(dataset).assign(CellType => [{ id: "CL:0000084", label: "T cell", n_cells: 2 }])

    expect(dataset.reload.cell_types.pluck(:name)).to eq(["T cell"])
    expect(dataset.tissues.pluck(:name)).to eq(["lung"])
  end

  it "keeps terms missing from the local ontologies by name and logs them, without validating prefixes" do
    assigner.assign(Tissue => [
      { id: "UBERON:9999999", label: "nowhere", n_cells: 3 },
      { id: "MONDO:0005015", label: "diabetes", n_cells: 2 }
    ])

    expect(dataset.tissues.pluck(:name, :ontology_term_id)).to contain_exactly(["nowhere", nil], ["diabetes", nil])
    expect(dataset.parsing_issues.pluck(:external_reference_id)).to contain_exactly("UBERON:9999999", "MONDO:0005015")
    expect(assigner.warnings.size).to eq(2)
  end

  it "links any term found in the local ontologies (validation is ASAP's job)" do
    term("FBbt:00004993", "wing")

    assigner.assign(CellType => [{ id: "FBbt:00004993", label: "wing", n_cells: 1 }])

    expect(dataset.cell_types.sole.ontology_term.identifier).to eq("FBbt:00004993")
    expect(dataset.parsing_issues).to be_empty
  end

  it "finds terms written with an underscore or as NCBI:txid" do
    term("CL:0000099", "interneuron")
    term("NCBITaxon:9606", "Homo sapiens")

    assigner.assign(
      CellType => [{ id: "CL_0000099", label: "PLI", n_cells: 4 }],
      Organism => [{ id: "NCBI:txid9606", label: "Homo sapiens", n_cells: 4 }]
    )

    expect(dataset.cell_types.pluck(:name)).to eq(["interneuron"])
    expect(dataset.organisms.first.ontology_term&.identifier).to eq("NCBITaxon:9606")
    expect(assigner.warnings).to be_empty
  end

  it "drops issues of the category from a previous assignment" do
    assigner.assign(Tissue => [{ id: "UBERON:9999999", label: "nowhere", n_cells: 3 }])
    term("UBERON:9999999", "somewhere")

    described_class.new(dataset).assign(Tissue => [{ id: "UBERON:9999999", label: "nowhere", n_cells: 3 }])

    expect(dataset.parsing_issues.where(resource: "Tissue")).to be_empty
    expect(dataset.tissues.pluck(:name)).to eq(["somewhere"])
  end

  it "skips unknown values and keeps labels without identifier by name" do
    assigner.assign(DevelopmentalStage => [
      { id: "unknown", label: "unknown", n_cells: 50 },
      { id: nil, label: "adult", n_cells: 5 }
    ])

    expect(dataset.developmental_stages.pluck(:name, :ontology_term_id)).to eq([["adult", nil]])
    expect(dataset.parsing_issues.pluck(:value)).to eq(["adult"])
  end

  it "reuses an ontology-linked record of the same name for values without identifier" do
    efo = term("EFO:0009922", "10x 3' v3")
    linked = Technology.create!(name: "10x 3' v3", ontology_term: efo)

    assigner.assign(Technology => [{ id: nil, label: "10X 3' v3" }])

    expect(dataset.technologies.to_a).to eq([linked])
    expect(dataset.parsing_issues).to be_empty
  end

  it "splits multi-valued disease identifiers" do
    term("MONDO:0005015", "diabetes mellitus")
    term("MONDO:0005148", "type 2 diabetes mellitus")

    assigner.assign(Disease => [
      { id: "MONDO:0005015 || MONDO:0005148", label: "diabetes || T2D", n_cells: 7 }
    ])

    expect(dataset.diseases.pluck(:name)).to contain_exactly("diabetes mellitus", "type 2 diabetes mellitus")
  end

  it "matches suspension types by lower-cased name without ontology" do
    assigner.assign(SuspensionType => [{ id: nil, label: "Cell", n_cells: 9 }, { id: nil, label: "na", n_cells: 1 }])

    expect(dataset.suspension_types.pluck(:name)).to eq(["cell"])
  end
end
