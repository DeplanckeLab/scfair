class Dataset < ApplicationRecord
  ASSOCIATION_METHODS = {
    Organism => :organisms,
    CellType => :cell_types,
    Tissue => :tissues,
    DevelopmentalStage => :developmental_stages,
    Disease => :diseases,
    Sex => :sexes,
    Technology => :technologies,
    SuspensionType => :suspension_types
  }.freeze

  CATEGORIES = ASSOCIATION_METHODS.keys.freeze

  thread_mattr_accessor :skip_indexing, default: false

  # Set by DatasetStatusUpdater from ASAP's scFAIR checks of the dataset's h5ad files:
  # processing   - waiting for ASAP to check the file(s)
  # completed    - ASAP checked at least one file (passed or not: see latest_compliance_check)
  # failed       - ASAP could not validate any of the files
  # unverifiable - no h5ad file, so ASAP cannot check the dataset
  # completed and unverifiable datasets are listed in search.
  enum :status, { processing: "processing", completed: "completed", failed: "failed", unverifiable: "unverifiable" }

  LISTED_STATUSES = %w[completed unverifiable].freeze

  has_and_belongs_to_many :sexes
  has_and_belongs_to_many :cell_types
  has_and_belongs_to_many :tissues
  has_and_belongs_to_many :developmental_stages
  has_and_belongs_to_many :organisms
  has_and_belongs_to_many :diseases
  has_and_belongs_to_many :technologies
  has_and_belongs_to_many :suspension_types

  has_many :links, class_name: "DatasetLink", dependent: :delete_all
  has_many :file_resources, dependent: :destroy
  has_many :compliance_checks, through: :file_resources
  has_many :parsing_issues

  belongs_to :study, primary_key: :doi, foreign_key: :doi, optional: true
  belongs_to :source, dependent: :destroy

  enum :facets_source, { api: "api", h5ad: "h5ad" }, prefix: :facets_from

  # A parser rewrites the facets from the source API whenever the API payload changes
  # (new parser_hash); mark them as API facets so H5adFacetImporter re-applies the
  # h5ad metadata on its next run.
  before_save :reset_h5ad_facets, if: -> { will_save_change_to_parser_hash? && facets_from_h5ad? }

  after_update :update_source_counters, if: :saved_change_to_status?
  after_destroy :decrement_source_counters

  after_commit on: [:create, :update] do
    IndexDatasetJob.perform_later(id) unless Dataset.skip_indexing
  end

  after_destroy do
    Search::DatasetIndexer.delete(id)
  end

  def associated_category_items_for(category)
    association_method = ASSOCIATION_METHODS[category]
    raise ArgumentError, "Invalid category: #{category}. Must be one of: #{CATEGORIES.join(', ')}" unless association_method
    send(association_method)
  end

  # Prefer preloaded file_resources -> compliance_checks to avoid N+1 on search lists.
  def latest_compliance_check
    checks =
      if association(:file_resources).loaded?
        file_resources.flat_map(&:compliance_checks)
      else
        compliance_checks
      end

    Array(checks).max_by { |check| [check.checked_at || Time.at(0), check.asap_id] }
  end

  private

  def reset_h5ad_facets
    self.facets_source = "api"
    self.facet_metadata_digest = nil
  end

  def update_source_counters
    return unless source.present?

    old_status, new_status = saved_change_to_status

    case old_status
    when "completed"
      source.decrement!(:completed_datasets_count)
    when "failed"
      source.decrement!(:failed_datasets_count)
    end

    case new_status
    when "completed"
      source.increment!(:completed_datasets_count)
    when "failed"
      source.increment!(:failed_datasets_count)
    end
  end

  def decrement_source_counters
    return unless source.present?

    if completed?
      source.decrement!(:completed_datasets_count)
    elsif failed?
      source.decrement!(:failed_datasets_count)
    end
  end
end
