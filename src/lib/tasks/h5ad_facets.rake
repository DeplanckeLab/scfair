namespace :h5ad_facets do
  desc "Replace dataset facets with the h5ad metadata imported from ASAP compliance checks " \
       "(run compliance_checks:import_from_asap first; DATASET_IDS=id1,id2, FORCE=1)"
  task import: :environment do
    dataset_ids = ENV["DATASET_IDS"].to_s.split(",").map(&:strip).reject(&:blank?)
    importer = H5adFacetImporter.new(dataset_ids: dataset_ids.presence, force: ENV["FORCE"] == "1")
    ok = importer.perform
    abort "h5ad_facets:import finished with errors" unless ok
  end
end
