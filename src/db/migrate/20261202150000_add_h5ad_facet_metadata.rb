class AddH5adFacetMetadata < ActiveRecord::Migration[8.0]
  FACET_JOIN_TABLES = %i[
    cell_types_datasets
    datasets_developmental_stages
    datasets_diseases
    datasets_organisms
    datasets_sexes
    datasets_suspension_types
    datasets_technologies
    datasets_tissues
  ].freeze

  def change
    # Facet block returned by ASAP's /compliance/checks?include=metadata:
    # { "n_obs", "n_vars", "facets" => { "cell_type" => [{ "id", "label", "n_cells" }] } }
    add_column :compliance_checks, :metadata, :jsonb

    # Number of cells carrying the term in the dataset's h5ad file(s); NULL when the
    # facet comes from a source API that has no per-cell counts.
    FACET_JOIN_TABLES.each do |table|
      add_column table, :n_cells, :bigint
    end

    # "api" (facets from the source API) or "h5ad" (facets from ASAP's file metadata).
    add_column :datasets, :facets_source, :string, null: false, default: "api"
    # Digest of the ASAP metadata last applied, so unchanged datasets are skipped.
    add_column :datasets, :facet_metadata_digest, :string
  end
end
