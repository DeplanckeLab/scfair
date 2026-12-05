desc "Set dataset statuses from ASAP's scFAIR checks (run after the compliance_checks imports)"
task validate_datasets: :environment do
  DatasetStatusUpdater.new.perform
end
