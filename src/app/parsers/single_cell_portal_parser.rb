# Imports public Broad Single Cell Portal (SCP) studies.
#
# For each new or changed study: /site/studies/{accession}, which gives the publications
# (DOI), the external resources (links) and the study files, and /studies/{accession}/annotations
# for the facets. When a study has an h5ad file, its download_url is stored as a
# FileResource: ASAP validates that same URL, and when the file carries scFAIR facet
# columns its metadata replaces the API facets (H5adFacetImporter).
class SingleCellPortalParser
  API_URL          = "https://singlecell.broadinstitute.org/single_cell/api/v1".freeze
  BASE_URL_EXPLORE = "https://singlecell.broadinstitute.org/single_cell/study/".freeze

  attr_reader :errors, :warnings

  def initialize
    @errors = []
    @warnings = []
  end

  def perform
    fetch_studies.each do |study_data|
      process_dataset(study_data)
    rescue => e
      @errors << "Study #{study_data[:accession]}: #{e.class}: #{e.message}"
    end

    @errors.empty?
  end

  private

  def fetch_studies
    ApiClient.get_json("#{API_URL}/site/studies")
  rescue => e
    @errors << "Error fetching studies: #{e.message}"
    []
  end

  def fetch_study(study_id)
    ApiClient.get_json("#{API_URL}/site/studies/#{study_id}")
  end

  def fetch_annotations(study_id)
    ApiClient.get_json("#{API_URL}/studies/#{study_id}/annotations")
  rescue => e
    @errors << "Error fetching annotations for study #{study_id}: #{e.message}"
    []
  end

  def process_dataset(study_data)
    study_id = study_data[:accession]
    return if study_id.blank?
    return if study_data.key?(:public) && study_data[:public] != true

    cell_count = study_data[:cell_count]
    return if cell_count.blank? || !cell_count.to_s.match?(/\A[0-9]+\z/) || cell_count.to_i.zero?

    detail = fetch_study(study_id)
    parser_hash = Digest::SHA256.hexdigest(study_data.to_s + detail.to_s)

    dataset = Dataset.find_or_initialize_by(source_reference_id: study_id)
    return if dataset.parser_hash == parser_hash

    dataset.assign_attributes(
      collection_id: study_id,
      source: source,
      source_url: "#{BASE_URL_EXPLORE}#{study_id}#study-summary",
      explorer_url: "#{BASE_URL_EXPLORE}#{study_id}",
      doi: doi_from(detail[:publications]),
      cell_count: cell_count,
      parser_hash: parser_hash
    )

    unless dataset.save
      @errors << "Failed to save dataset #{study_id}: #{dataset.errors.full_messages.join(', ')}"
      return
    end

    update_file_resources(dataset, pick_h5ad_file(detail[:study_files]))
    # A (re)parsed study is back on its API facets (Dataset#reset_h5ad_facets) until
    # H5adFacetImporter applies the h5ad metadata again; files without any scFAIR facet
    # column keep them for good.
    assign_facets(dataset, fetch_annotations(study_id))
    update_links(dataset, detail[:external_resources])

    puts "Imported #{dataset.id}"
  end

  def source
    @source ||= Source.find_or_create_by(slug: "scp") do |source|
      source.name = "Single Cell Portal"
      source.logo = "single_cell_portal.svg"
    end
  end

  def doi_from(publications)
    Array(publications).grep(Hash).each do |publication|
      doi = publication[:url].to_s[%r{doi\.org/(.+)}, 1]
      return doi if doi.present?
    end
    nil
  end

  # The h5ad file ASAP validates for the study (ExternalCatalog::BroadScpCatalog): among
  # the AnnData files that have a download_url, a "raw"/"count" one if any, else the
  # smallest.
  def pick_h5ad_file(study_files)
    # For a detached study SCP sends a message instead of the list ("Unavailable (cannot
    # load study workspace or bucket)").
    files = Array(study_files).grep(Hash).select do |file|
      (file[:file_type].to_s == "AnnData" || file[:name].to_s.downcase.end_with?(".h5ad")) && file[:download_url].present?
    end
    return nil if files.empty?

    raw = files.select { |file| file[:name].to_s.match?(/raw|count/i) }
    (raw.presence || files).min_by do |file|
      size = file[:upload_file_size].to_i
      size.positive? ? size : Float::INFINITY
    end
  end

  # Keeps only the picked h5ad file (if any) as the study's file resource.
  def update_file_resources(dataset, h5ad)
    keep = []
    if h5ad
      resource = dataset.file_resources.find_or_initialize_by(url: h5ad[:download_url])
      resource.filetype = "h5ad"
      resource.title = h5ad[:name].to_s.truncate(255).presence
      resource.save!
      keep << resource.id
    end
    dataset.file_resources.where.not(id: keep).find_each(&:destroy!)
  end

  SKIP_VALUES = ["nan", "--unspecified--", "n/a", "na"].freeze
  SEX_IDENTIFIERS = {
    "male" => "PATO:0000384", "m" => "PATO:0000384",
    "female" => "PATO:0000383", "f" => "PATO:0000383",
    "mixed" => "PATO:0001338"
  }.freeze
  # Ontology IDs in SCP annotations use "_" or ":" (e.g. NCBITaxon_9606, CL:0000236).
  ONTOLOGY_ID_RE = /\A[A-Za-z]+[_:][A-Za-z0-9]+\z/

  # SCP annotations are [{ name:, values: [...] }], following the SCP metadata convention:
  # ontology IDs in <field> with their labels in <field>__ontology_label (same order).
  # Free-text columns (e.g. "Cell_Type") are not read. A category whose annotation is
  # absent is left empty.
  CONVENTION_FIELDS = {
    "species" => Organism,
    "cell_type" => CellType,
    "organ" => Tissue,
    "disease" => Disease,
    "library_preparation_protocol" => Technology
  }.freeze

  def assign_facets(dataset, annotations_data)
    return unless annotations_data.is_a?(Array) && annotations_data.any?

    values = ->(name) { annotations_data.find { |a| a[:name] == name }&.dig(:values) }
    entries = {}

    CONVENTION_FIELDS.each do |field, category|
      ids = values.call(field) or next
      labels = Array(values.call("#{field}__ontology_label"))
      labels = [] unless labels.size == ids.size
      entries[category] = ids.each_with_index.filter_map { |id, i| term(id, labels[i]) }.uniq
    end
    if (sexes = values.call("sex"))
      entries[Sex] = sexes.uniq.filter_map { |value| SEX_IDENTIFIERS[value.to_s.strip.downcase] }.uniq.map { |id| { id: id } }
    end

    assigner = DatasetFacetAssigner.new(dataset)
    assigner.assign(entries)
    @warnings.concat(assigner.warnings)
  end

  # { id:, label: } for an annotation value: an ontology ID ("CL_0000236" -> "CL:0000236")
  # or a free-text label. nil for empty / unspecified values.
  def term(value, label = nil)
    value = value.to_s.strip
    label = label.to_s.strip
    return nil if value.blank? || SKIP_VALUES.include?(value.downcase)

    if value.match?(ONTOLOGY_ID_RE)
      { id: value.include?(":") ? value : value.sub("_", ":"), label: SKIP_VALUES.include?(label.downcase) ? nil : label.presence }
    else
      { label: value }
    end
  end

  def update_links(dataset, external_resources)
    dataset.links.clear
    Array(external_resources).grep(Hash).each do |resource|
      url = resource[:url].to_s.strip
      next if url.blank?

      name = resource[:title].presence || resource[:description].presence
      link = dataset.links.where("url ILIKE ?", url).first_or_initialize(url: url, name: name)
      # A malformed link (e.g. without http/https) is dropped, not the whole study.
      @warnings << "Study #{dataset.source_reference_id}: link skipped (#{link.errors.full_messages.join(', ')}): #{url}" unless link.persisted? || link.save
    end
  end
end
