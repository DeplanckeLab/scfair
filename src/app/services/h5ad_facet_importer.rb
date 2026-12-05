# Replaces dataset facets (cell type, tissue, ...) with the metadata ASAP extracted from
# the dataset's h5ad files, as stored on compliance_checks.metadata by the compliance
# check importers.
#
# - Each h5ad FileResource contributes the metadata of its linked compliance check.
# - A dataset is updated only once every h5ad file has a check (passed, failed or
#   without metadata): until then it keeps its current facets.
# - Files whose check carries no metadata are ignored; if none of a dataset's files has
#   metadata, or the metadata has no facet value at all, the dataset keeps its API facets
#   (and gets them back if they had been replaced).
# - Otherwise the file is the reference for every category (dataset.facets_source is
#   "h5ad"): a category the files do not carry, or carry only as "unknown", is emptied
#   rather than kept from the API.
# - Facet values of several files are merged and their cell counts summed.
# - Datasets whose merged metadata is unchanged since the last run are skipped.
class H5adFacetImporter
  # ASAP facet name => scFAIR facet model. Facets not listed (e.g. self_reported_ethnicity)
  # have no scFAIR counterpart and are ignored.
  FACET_CATEGORIES = {
    "cell_type" => CellType,
    "tissue" => Tissue,
    "development_stage" => DevelopmentalStage,
    "disease" => Disease,
    "organism" => Organism,
    "sex" => Sex,
    "assay" => Technology,
    "suspension_type" => SuspensionType
  }.freeze

  attr_reader :updated, :unchanged, :pending, :without_metadata, :restored, :errors, :warnings

  def initialize(dataset_ids: nil, force: false)
    @dataset_ids = dataset_ids
    @force = force
    @updated = 0
    @unchanged = 0
    @pending = 0
    @without_metadata = 0
    @restored = 0
    @errors = []
    @warnings = []
  end

  def perform
    scope = Dataset.where(id: FileResource.where(filetype: "h5ad").select(:dataset_id))
    scope = scope.where(id: @dataset_ids) if @dataset_ids.present?
    total = scope.count
    puts "Applying h5ad facet metadata to #{total} datasets with h5ad files"

    scope.includes(file_resources: :compliance_checks).find_each.with_index(1) do |dataset, index|
      import_dataset(dataset)
      puts "progress #{index}/#{total} #{summary_counts}" if (index % 200).zero?
    end

    puts "Done. #{summary_counts}"
    @errors.first(20).each { |message| puts "  error: #{message}" }
    @errors.empty?
  end

  def import_dataset(dataset)
    h5ad_files = dataset.file_resources.select(&:h5ad?)
    checks = h5ad_files.map { |file| latest_check(file) }

    if checks.any?(&:nil?)
      @pending += 1
      return :pending
    end

    metadata = checks.map(&:metadata).select { |m| m.is_a?(Hash) && m["facets"].is_a?(Hash) }
    if metadata.empty?
      @without_metadata += 1
      return :without_metadata
    end

    merged = merge(metadata)

    # Files without any scFAIR facet column (e.g. ASAP projects before v8: "facets": {})
    # say nothing about the facets: the dataset keeps, or gets back, its API facets.
    if merged["facets"].values.all?(&:empty?)
      restore_api_facets(dataset) if dataset.facets_from_h5ad?
      @without_metadata += 1
      return :without_metadata
    end

    digest = Digest::SHA256.hexdigest(JSON.generate(merged))
    if !@force && dataset.facets_from_h5ad? && dataset.facet_metadata_digest == digest
      @unchanged += 1
      return :unchanged
    end

    apply(dataset, merged, digest)
    @updated += 1
    :updated
  rescue => e
    @errors << "Dataset #{dataset.id} (#{dataset.source_reference_id}): #{e.class}: #{e.message}"
    :error
  end

  private

  def latest_check(file_resource)
    file_resource.compliance_checks.max_by { |check| [check.checked_at || Time.at(0), check.asap_id] }
  end

  # { "n_obs" => Integer|nil, "facets" => { "cell_type" => [{ "id", "label", "n_cells" }] } }
  # with entries of the same (id, label) summed across files and sorted for a stable digest.
  def merge(metadata_list)
    facets = Hash.new { |hash, key| hash[key] = {} }
    n_obs = nil

    metadata_list.each do |metadata|
      n_obs = (n_obs || 0) + metadata["n_obs"].to_i if metadata["n_obs"].present?

      metadata["facets"].each do |name, entries|
        next unless FACET_CATEGORIES.key?(name)

        Array(entries).each do |entry|
          next unless entry.is_a?(Hash)

          key = [entry["id"].to_s.strip.presence, entry["label"].to_s.strip.presence]
          next if key.all?(&:nil?)

          merged = facets[name][key] ||= { "id" => key[0], "label" => key[1], "n_cells" => nil }
          merged["n_cells"] = (merged["n_cells"] || 0) + entry["n_cells"].to_i unless entry["n_cells"].nil?
        end
      end
    end

    {
      "n_obs" => n_obs,
      "facets" => facets.keys.sort.to_h do |name|
        [name, facets[name].values.sort_by { |e| [e["id"].to_s, e["label"].to_s] }]
      end
    }
  end

  def apply(dataset, merged, digest)
    # Every category is replaced, including those the files do not carry.
    entries_by_category = FACET_CATEGORIES.to_h do |name, category|
      entries = Array(merged["facets"][name]).map do |entry|
        { id: entry["id"], label: entry["label"], n_cells: entry["n_cells"] }
      end
      [category, entries]
    end

    Dataset.transaction do
      assigner = DatasetFacetAssigner.new(dataset)
      assigner.assign(entries_by_category)
      @warnings.concat(assigner.warnings)

      dataset.facets_source = "h5ad"
      dataset.facet_metadata_digest = digest
      dataset.cell_count = merged["n_obs"] if merged["n_obs"].to_i.positive?
      dataset.save!
    end
  end

  # The API facets were replaced: clearing parser_hash makes the next api_updates parse the
  # dataset again and assign them back.
  def restore_api_facets(dataset)
    dataset.update!(facets_source: "api", facet_metadata_digest: nil, parser_hash: "")
    @restored += 1
  end

  def summary_counts
    "updated=#{@updated} unchanged=#{@unchanged} pending=#{@pending} " \
      "without_metadata=#{@without_metadata} restored_api=#{@restored} errors=#{@errors.size} warnings=#{@warnings.size}"
  end
end
