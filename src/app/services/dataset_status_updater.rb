# Sets each dataset's status from ASAP's scFAIR checks of its h5ad files (imported as
# ComplianceCheck rows linked to the FileResource). scFAIR runs no checks of its own.
#
#   unverifiable - the dataset has no h5ad file, so ASAP cannot check it
#   completed    - ASAP finished a check of at least one h5ad file (passed or not)
#   failed       - every h5ad file has a check and all of them failed (ASAP could not
#                  read or validate the file)
#   processing   - otherwise: ASAP has not checked the file(s) yet
class DatasetStatusUpdater
  attr_reader :changes

  def initialize(scope: Dataset.all)
    @scope = scope
    @changes = Hash.new(0)
  end

  def perform
    total = @scope.count
    puts "Updating the status of #{total} datasets from ASAP checks"

    @scope.includes(file_resources: :compliance_checks).find_each do |dataset|
      status = status_for(dataset)
      next if dataset.status == status

      @changes["#{dataset.status} -> #{status}"] += 1
      dataset.update!(status: status)
    end

    puts "Done. #{@changes.any? ? @changes.map { |change, n| "#{change}: #{n}" }.join(', ') : 'no change'}"
    true
  end

  def status_for(dataset)
    checks = dataset.file_resources.select(&:h5ad?).map do |file|
      file.compliance_checks.max_by { |check| [check.checked_at || Time.at(0), check.asap_id] }
    end
    return "unverifiable" if checks.empty?
    return "completed" if checks.any? { |check| check&.status == "completed" }
    return "failed" if checks.all? { |check| check&.status == "failed" }

    "processing"
  end
end
