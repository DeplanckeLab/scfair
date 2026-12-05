class AsapParser
  BASE_URL = "https://asap.epfl.ch/projects.json"

  attr_reader :errors, :warnings

  def initialize
    @errors = []
    @warnings = []
  end

  def perform
    fetch_collections.each do |collection_data|
      process_dataset(collection_data)
    end

    @errors.empty?
  end

  private

  def fetch_collections
    response = HTTParty.get(BASE_URL)
    JSON.parse(response.body, symbolize_names: true)
  rescue => e
    @errors << "Error fetching collections: #{e.message}"
    []
  end

  def process_dataset(data)
    parser_hash = Digest::SHA256.hexdigest(data.to_s)
    dataset = Dataset.find_or_initialize_by(source_reference_id: data[:public_key])
    dataset.source_version = data[:version].to_s.presence

    if dataset.persisted? && dataset.parser_hash == parser_hash
      dataset.save! if dataset.changed?
      return
    end

    dataset_data = {
      collection_id: "ASAP000000",
      source: source,
      source_url: "https://asap.epfl.ch/projects.json",
      explorer_url: "https://asap.epfl.ch/projects/#{data[:public_key]}",
      doi: data[:doi],
      cell_count: data[:nber_cols],
      source_version: data[:version].to_s.presence,
      parser_hash: parser_hash
    }

    dataset.assign_attributes(dataset_data)

    if dataset.save
      assign_facets(dataset, data)
      update_file_resources(dataset, extract_files(data))
      update_links(dataset, data.dig(:experiments))

      puts "Imported #{dataset.id}"
    else
      @errors << "Failed to save dataset #{data[:public_key]}: #{dataset.errors.full_messages.join(', ')}"
    end
  end

  def source
    @source ||= Source.find_or_create_by(slug: "asap") do |source|
      source.name = "ASAP"
      source.logo = "asap.svg"
    end
  end

  SEX_IDENTIFIERS = { "male" => "PATO:0000384", "female" => "PATO:0000383" }.freeze

  # ASAP lists facets as [{ name:, identifier: }]; organism as a name plus an NCBI tax_id;
  # technologies as strings or { name:, identifier: }.
  def assign_facets(dataset, data)
    assigner = DatasetFacetAssigner.new(dataset)
    assigner.assign(
      CellType => cell_type_terms(data),
      Organism => [{ id: data[:tax_id].present? ? "NCBITaxon:#{data[:tax_id]}" : nil, label: data[:organism] }],
      Sex => terms(data[:sex]).map { |t| t.merge(id: t[:id].presence || SEX_IDENTIFIERS[t[:label].to_s.strip.downcase]) },
      DevelopmentalStage => terms(data[:developmental_stage]),
      Disease => terms(data[:disease]),
      Tissue => terms(data[:tissue]),
      Technology => Array(data[:technology]).flatten.map do |tech|
        tech.is_a?(Hash) ? { id: tech[:identifier], label: tech[:name] } : { label: tech.to_s }
      end
    )
    @warnings.concat(assigner.warnings)
  end

  def cell_type_terms(data)
    return terms(data[:cell_type]) if data[:annotation_groups].blank?

    data[:annotation_groups].flat_map do |group|
      Array(group[:annotations]).flat_map { |annotation| terms(annotation[:cell_ontology_terms]) }
    end.uniq
  end

  def terms(list)
    Array(list).map { |t| { id: t[:identifier], label: t[:name] } }.uniq
  end

  def extract_files(data)
    [
      {
        url: "https://asap.epfl.ch/projects/#{data[:key]}/get_file?filename=parsing/output.h5ad",
        filetype: "h5ad"
      }
    ]
  end

  def update_file_resources(dataset, files)
    files.each do |file|
      next if file[:url].blank?

      filetype = file[:filetype].to_s.downcase
      next unless filetype.in?(FileResource::VALID_FILETYPES)

      resource = dataset.file_resources.find_or_initialize_by(
        url: file[:url],
        filetype: filetype
      )
      resource.title = file[:title].presence
      resource.save!
    end
  end

  def update_links(dataset, experiments)
    dataset.links.clear
    experiments.each do |experiment|
      dataset.links.find_or_create_by(url: experiment[:url])
    end
  end
end
