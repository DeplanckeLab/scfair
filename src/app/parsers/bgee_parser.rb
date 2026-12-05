class BgeeParser
  # Current Bgee API (release 16: files under ftp/bgee_v16_0/). The former
  # api.bgee.org/api_15_1 endpoint is behind a Cloudflare bot check.
  BASE_URL = "https://www.bgee.org/api/?page=data&action=experiments&data_type=SC_RNA_SEQ&get_results=1&offset=0&limit=1000"
  DATASET_URL = lambda { |experiment_id| "https://www.bgee.org/api/?page=data&exp_id=#{experiment_id}" }

  attr_reader :errors, :warnings

  def initialize
    @errors = []
    @warnings = []
  end

  def perform
    fetch_collection_ids.each do |id|
      process_collection(id)
    end

    @errors.empty?
  end

  private

  def fetch_collection_ids
    collections = ApiClient.get_json(BASE_URL)
    collections.dig(:data, :results, :SC_RNA_SEQ)&.map { |collection| collection.dig(:xRef, :xRefId) } || []
  rescue => e
    @errors << "Error fetching collections: #{e.message}"
    []
  end

  def process_collection(id)
    return unless id

    data = ApiClient.get_json(DATASET_URL.call(id))

    if data[:status] == "SUCCESS" && data[:data].present?
      process_experiment_data(data[:data], id)
    end
  rescue => e
    @errors << "Error processing collection #{id}: #{e.message}"
  end

  def process_experiment_data(experiment_data, experiment_id)
    experiment = experiment_data[:experiment]
    return unless experiment

    assays = experiment_data[:assays] || []

    collection_data = {
      source_reference_id: experiment_id,
      collection_id: experiment_id,
      source: source,
      source_url: DATASET_URL.call(experiment_id),
      explorer_url: "https://www.bgee.org/experiment/#{experiment_id}",
      doi: experiment[:dOI],
      cell_count: experiment[:numberOfAnnotatedCells],
      parser_hash: Digest::SHA256.hexdigest(experiment_data.to_s)
    }

    dataset = Dataset.find_or_initialize_by(source_reference_id: collection_data[:source_reference_id])
    return if dataset.parser_hash == collection_data[:parser_hash]

    dataset.assign_attributes(collection_data)

    if dataset.save
      download_files = experiment[:downloadFiles] || []
      xref_url = experiment[:xRef]&.dig(:xRefURL)
      links = [xref_url].compact.uniq

      assign_facets(dataset, assays)
      update_links(dataset, links)
      update_file_resources(dataset, download_files)

      puts "Imported #{dataset.id}"
    else
      @errors << "Failed to save dataset #{collection_data[:source_reference_id]}: #{dataset.errors.full_messages.join(", ")}"
    end
  rescue => e
    @errors << "Error processing experiment data for #{experiment_id}: #{e.message}"
  end

  def source
    @source ||= Source.find_or_create_by(slug: "bgee") do |source|
      source.name = "Bgee"
      source.logo = "bgee.svg"
    end
  end

  SEX_IDENTIFIERS = { "male" => "PATO:0000384", "female" => "PATO:0000383", "mixed" => "PATO:0001338" }.freeze
  # Bgee single-cell experiments only cover healthy samples.
  HEALTHY = { id: "PATO:0000461", label: "normal" }.freeze

  # Bgee describes each assay's condition as { cellType:, anatEntity:, devStage:, species: { id: <tax id> }, sex: }.
  def assign_facets(dataset, assays)
    conditions = assays.map { |assay| assay.dig(:annotation, :rawDataCondition) }.select { |c| c.is_a?(Hash) }
    terms = lambda do |key|
      conditions.map { |c| c[key] }.select { |t| t.is_a?(Hash) && t[:id].present? }
                .map { |t| { id: t[:id], label: t[:name] } }.uniq
    end

    assigner = DatasetFacetAssigner.new(dataset)
    assigner.assign(
      CellType => terms.call(:cellType),
      Tissue => terms.call(:anatEntity),
      DevelopmentalStage => terms.call(:devStage).map { |t| t.merge(label: t[:label].to_s.gsub(/\s*\([^)]*\)\s*/, "").strip) },
      Organism => terms.call(:species).map { |t| t.merge(id: "NCBITaxon:#{t[:id]}") },
      Sex => conditions.filter_map { |c| SEX_IDENTIFIERS[c[:sex].to_s.strip.downcase] }.uniq.map { |id| { id: id } },
      Disease => [HEALTHY],
      Technology => assays.filter_map { |a| a.dig(:library, :technology) }.select { |t| t.is_a?(Hash) }
                          .map { |t| t[:protocolName] }.select(&:present?).uniq.map { |name| { label: name } }
    )
    @warnings.concat(assigner.warnings)
  end

  def update_file_resources(dataset, assets_data)
    return if assets_data.blank?

    assets_data.each do |asset|
      next if asset.nil?

      file_name = asset[:fileName].to_s
      filetype = extract_filetype(asset, file_name)
      next unless filetype.in?(FileResource::VALID_FILETYPES)

      resource = dataset.file_resources.find_or_initialize_by(
        url: build_file_url(asset[:path], file_name),
        filetype: filetype
      )
      resource.title = asset[:title].presence || file_name.presence
      resource.save!
    end
  end

  def extract_filetype(asset, file_name)
    explicit_type = asset[:filetype].presence || asset[:fileType].presence
    normalized_explicit_type = explicit_type.to_s.downcase
    return normalized_explicit_type if normalized_explicit_type.in?(FileResource::VALID_FILETYPES)

    return "tsv.gz" if file_name.downcase.end_with?(".tsv.gz")

    File.extname(file_name).delete(".").downcase
  end

  def build_file_url(path, file_name)
    base_path = path.to_s
    safe_base_path = base_path.end_with?("/") ? base_path : "#{base_path}/"
    encoded_file_name = ERB::Util.url_encode(file_name.to_s).gsub("%2F", "/")

    "#{safe_base_path}#{encoded_file_name}"
  end

  def update_links(dataset, links)
    dataset.links.clear

    links.each do |url|
      next unless url.present?

      dataset.links.find_or_create_by(url: url)
    rescue => e
      @errors << "Error creating dataset link for URL #{url}: #{e.message}"
    end
  end
end
