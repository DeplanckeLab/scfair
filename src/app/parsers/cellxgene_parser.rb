Collection = Struct.new(:id, :url, :doi, :links) do
  def initialize(id:, url:, doi:, links:)
    super(id, url, doi, links)
  end
end

class CellxgeneParser
  BASE_URL = "https://api.cellxgene.cziscience.com/curation/v1/collections/".freeze

  attr_reader :errors, :warnings

  def initialize
    @errors = []
    @warnings = []
  end

  def perform
    fetch_collections.each do |collection_data|
      collection = process_collection(collection_data)

      datasets = fetch_collection(collection.id).fetch(:datasets, [])
      datasets.each do |dataset_data|
        process_dataset(dataset_data, collection)
      end
    end

    @errors.empty?
  end

  private

  def fetch_collections
    ApiClient.get_json(BASE_URL)
  rescue => e
    @errors << "Error fetching collections: #{e.message}"
    []
  end

  def fetch_collection(id)
    return unless id

    ApiClient.get_json("#{BASE_URL}#{id}")
  rescue => e
    @errors << "Error fetching collection data for #{id}: #{e.message}"
    {}
  end

  def process_collection(data)
    Collection.new(
      id: data.fetch(:collection_id),
      url: data.fetch(:collection_url, ""),
      doi: data.fetch(:doi, ""),
      links: data.fetch(:links, [])
    )
  end

  def process_dataset(data, collection)
    parser_hash = Digest::SHA256.hexdigest(data.to_s)

    dataset = Dataset.find_or_initialize_by(source_reference_id: data[:dataset_id])

    return if dataset.parser_hash == parser_hash

    Dataset.transaction do
      dataset.assign_attributes(
        collection_id: collection.id,
        source: source,
        source_url: collection.url,
        explorer_url: data.fetch(:explorer_url, ""),
        doi: collection.doi,
        cell_count: data.fetch(:cell_count, 0),
        parser_hash: parser_hash
      )

      dataset.save!

      assign_facets(dataset, data)
      update_file_resources(dataset, data.fetch(:assets))
      update_links(dataset, collection.links)
    end

    puts "Imported #{dataset.id}"
  rescue ActiveRecord::RecordInvalid => e
    @errors << "Failed to save dataset #{data[:dataset_id]}: #{e.record.errors.full_messages.join(", ")}"
  rescue ActiveRecord::ActiveRecordError => e
    @errors << "Failed to process dataset #{data[:dataset_id]}: #{e.message}"
  end

  def source
    @source ||= Source.find_or_create_by(slug: "cxg") do |source|
      source.name = "CELLxGENE"
      source.logo = "cellxgene.svg"
    end
  end

  # CELLxGENE lists each facet as [{ label:, ontology_term_id: }]; suspension_type as strings.
  def assign_facets(dataset, data)
    terms = ->(key) { Array(data[key]).map { |t| { id: t[:ontology_term_id], label: t[:label] } } }

    assigner = DatasetFacetAssigner.new(dataset)
    assigner.assign(
      Sex => terms.call(:sex),
      CellType => terms.call(:cell_type),
      Tissue => terms.call(:tissue),
      DevelopmentalStage => terms.call(:development_stage),
      Organism => terms.call(:organism),
      Disease => terms.call(:disease),
      Technology => terms.call(:assay),
      SuspensionType => Array(data[:suspension_type]).grep(String).map { |name| { label: name } }
    )
    @warnings.concat(assigner.warnings)
  end

  def update_file_resources(dataset, assets_data)
    keep_ids = []

    assets_data.each do |asset_hash|
      filetype = asset_hash.fetch(:filetype, "").to_s.downcase
      next unless filetype.in?(FileResource::VALID_FILETYPES)

      url = asset_hash.fetch(:url, "")
      resource = dataset.file_resources.find_by(url: url, filetype: filetype)

      # CELLxGENE rotates asset UUIDs on revision; update the single existing
      # resource of this filetype in place so we do not leave stale URLs behind.
      if resource.nil?
        same_type = dataset.file_resources.where(filetype: filetype).to_a
        resource = same_type.first if same_type.size == 1
      end

      resource ||= dataset.file_resources.build(filetype: filetype)
      resource.url = url
      resource.title = asset_hash[:title].presence
      resource.save!
      keep_ids << resource.id
    end

    dataset.file_resources.where.not(id: keep_ids).find_each(&:destroy!)
  end

  def update_links(dataset, links_data)
    dataset.links.clear
    # A collection can list the same URL more than once: keep the first.
    links_data.uniq { |link_hash| link_hash.fetch(:link_url, "").to_s.strip }.each do |link_hash|
      url = link_hash.fetch(:link_url, "").to_s.strip
      next if url.blank?

      dataset.links.create!(
        url: url,
        name: link_hash[:link_name].presence
      )
    end
  end
end
