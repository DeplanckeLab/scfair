require "rails_helper"

# Each parser maps its API payload to { id:, label: } facet entries and hands them to
# DatasetFacetAssigner. HTTP calls are stubbed.
RSpec.describe "source parsers" do
  before { Dataset.skip_indexing = true }
  after { Dataset.skip_indexing = false }

  def term(identifier, name)
    OntologyTerm.create!(identifier: identifier, name: name)
  end

  def stub_get(url, payload)
    response = double(code: 200, headers: { "content-type" => "application/json" }, body: payload.to_json)
    allow(HTTParty).to receive(:get).with(url, any_args).and_return(response)
  end

  def facets(dataset)
    dataset.reload
    Dataset::ASSOCIATION_METHODS.values.to_h { |assoc| [assoc, dataset.public_send(assoc).pluck(:name).sort] }
  end

  before do
    term("CL:0000236", "B cell")
    term("UBERON:0002048", "lung")
    term("NCBITaxon:9606", "Homo sapiens")
    term("PATO:0000383", "female")
    term("PATO:0000384", "male")
    term("PATO:0000461", "normal")
    term("HsapDv:0000087", "human adult stage")
    term("EFO:0009922", "10x 3' v3")
  end

  describe CellxgeneParser do
    it "maps the curation API facets" do
      parser = described_class.new
      stub_get(described_class::BASE_URL, [{
        collection_id: "col1", collection_url: "https://cxg/col1", doi: "10.1/x",
        links: [
          { link_url: "https://example.org/paper", link_name: "Paper" },
          { link_url: "https://example.org/paper", link_name: "Paper again" }
        ]
      }])
      stub_get("#{described_class::BASE_URL}col1", {
        datasets: [{
          dataset_id: "ds1", explorer_url: "https://cxg/e/ds1", cell_count: 10,
          sex: [{ label: "female", ontology_term_id: "PATO:0000383" }, { label: "unknown", ontology_term_id: "unknown" }],
          cell_type: [{ label: "B cell", ontology_term_id: "CL:0000236" }],
          tissue: [{ label: "lung", ontology_term_id: "UBERON:0002048" }],
          development_stage: [{ label: "adult", ontology_term_id: "HsapDv:0000087" }],
          organism: [{ label: "Homo sapiens", ontology_term_id: "NCBITaxon:9606" }],
          disease: [{ label: "normal", ontology_term_id: "PATO:0000461" }],
          assay: [{ label: "10x 3' v3", ontology_term_id: "EFO:0009922" }],
          suspension_type: ["cell"],
          assets: [{ filetype: "H5AD", url: "https://cxg/ds1.h5ad" }]
        }]
      })

      parser.perform

      dataset = Dataset.find_by!(source_reference_id: "ds1")
      expect(facets(dataset)).to eq(
        sexes: ["female"], cell_types: ["B cell"], tissues: ["lung"], developmental_stages: ["human adult stage"],
        organisms: ["Homo sapiens"], diseases: ["normal"], technologies: ["10x 3' v3"], suspension_types: ["cell"]
      )
      expect(dataset.file_resources.pluck(:filetype)).to eq(["h5ad"])
      # The same link listed twice by the collection is stored once.
      expect(dataset.links.pluck(:url, :name)).to eq([["https://example.org/paper", "Paper"]])
    end
  end

  describe AsapParser do
    it "maps project facets, tax_id organisms and unlabelled sexes" do
      stub_get(described_class::BASE_URL, [{
        public_key: "ASAP1", key: "abc", doi: nil, nber_cols: 5, version: 3,
        organism: "Homo sapiens", tax_id: 9606,
        cell_type: [{ name: "B cell", identifier: "CL:0000236" }],
        sex: [{ name: "Male", identifier: nil }],
        tissue: [{ name: "lung", identifier: "UBERON:0002048" }],
        technology: ["10X 3' v3"],
        experiments: []
      }])

      described_class.new.perform

      dataset = Dataset.find_by!(source_reference_id: "ASAP1")
      result = facets(dataset)
      expect(result.slice(:cell_types, :organisms, :sexes, :tissues)).to eq(
        cell_types: ["B cell"], organisms: ["Homo sapiens"], sexes: ["male"], tissues: ["lung"]
      )
      # No identifier for the technology: kept by name (10X normalised to 10x).
      expect(dataset.technologies.pluck(:name)).to eq(["10x 3' v3"])
    end
  end

  describe BgeeParser do
    it "maps assay conditions" do
      stub_get(described_class::BASE_URL, { data: { results: { SC_RNA_SEQ: [{ xRef: { xRefId: "EXP1" } }] } } })
      stub_get(described_class::DATASET_URL.call("EXP1"), {
        status: "SUCCESS",
        data: {
          experiment: { dOI: "10.1/b", numberOfAnnotatedCells: 7, downloadFiles: [], xRef: { xRefURL: "https://bgee/EXP1" } },
          assays: [{
            annotation: { rawDataCondition: {
              cellType: { id: "CL:0000236", name: "B cell" },
              anatEntity: { id: "UBERON:0002048", name: "lung" },
              devStage: { id: "HsapDv:0000087", name: "adult (human)" },
              species: { id: 9606, name: "Homo sapiens" },
              sex: "female"
            } },
            library: { technology: { protocolName: "10x 3' v3" } }
          }]
        }
      })

      described_class.new.perform

      expect(facets(Dataset.find_by!(source_reference_id: "EXP1"))).to eq(
        sexes: ["female"], cell_types: ["B cell"], tissues: ["lung"], developmental_stages: ["human adult stage"],
        organisms: ["Homo sapiens"], diseases: ["normal"], technologies: ["10x 3' v3"], suspension_types: []
      )
    end
  end

  describe SingleCellPortalParser do
    let(:api) { described_class::API_URL }

    before do
      stub_get("#{api}/site/studies", [
        { accession: "SCP1", cell_count: 12, public: true },
        { accession: "SCP2", cell_count: 5, public: true }
      ])
    end

    it "takes facets from the annotations API" do
      stub_get("#{api}/site/studies/SCP1", {
        publications: [{ url: "https://doi.org/10.1038/x1" }],
        external_resources: [{ title: "Code", url: "https://example.org/code" }],
        study_files: [{ name: "matrix.mtx.gz", file_type: "MM Coordinate Matrix", download_url: "https://scp/dl?filename=matrix.mtx.gz" }]
      })
      stub_get("#{api}/site/studies/SCP2", { study_files: [] })
      stub_get("#{api}/studies/SCP1/annotations", [
        { name: "species", values: ["NCBITaxon_9606"] },
        { name: "species__ontology_label", values: ["Homo sapiens"] },
        { name: "cell_type", values: ["CL_0000236", "--Unspecified--"] },
        { name: "organ", values: ["UBERON_0002048"] },
        { name: "organ__ontology_label", values: ["lung"] },
        { name: "Cell_Type", values: ["free text"] },
        { name: "sex", values: ["F", "M"] },
        { name: "disease", values: ["PATO_0000461"] },
        { name: "library_preparation_protocol", values: ["EFO_0009922"] }
      ])
      stub_get("#{api}/studies/SCP2/annotations", [])

      described_class.new.perform

      dataset = Dataset.find_by!(source_reference_id: "SCP1")
      expect(facets(dataset)).to eq(
        sexes: ["female", "male"], cell_types: ["B cell"], tissues: ["lung"], developmental_stages: [],
        organisms: ["Homo sapiens"], diseases: ["normal"], technologies: ["10x 3' v3"], suspension_types: []
      )
      expect(dataset.doi).to eq("10.1038/x1")
      expect(dataset.links.pluck(:url, :name)).to eq([["https://example.org/code", "Code"]])
      expect(dataset.file_resources).to be_empty
    end

    it "stores the h5ad file ASAP validates and still takes the API facets" do
      stub_get("#{api}/site/studies/SCP1", {
        study_files: [
          { name: "all.h5ad", file_type: "AnnData", upload_file_size: 900, download_url: "https://scp/dl?filename=all.h5ad" },
          { name: "raw_counts.h5ad", file_type: "AnnData", upload_file_size: 2000, download_url: "https://scp/dl?filename=raw_counts.h5ad" },
          { name: "small.h5ad", file_type: "AnnData", upload_file_size: 10, download_url: nil }
        ]
      })
      stub_get("#{api}/site/studies/SCP2", { study_files: [] })
      stub_get("#{api}/studies/SCP1/annotations", [{ name: "species", values: ["NCBITaxon_9606"] }])
      stub_get("#{api}/studies/SCP2/annotations", [])

      described_class.new.perform

      dataset = Dataset.find_by!(source_reference_id: "SCP1")
      expect(dataset.file_resources.pluck(:url, :filetype)).to eq([["https://scp/dl?filename=raw_counts.h5ad", "h5ad"]])
      # Until H5adFacetImporter applies the file's metadata (if it carries any facet).
      expect(dataset.organisms.pluck(:name)).to eq(["Homo sapiens"])
    end
  end
end
