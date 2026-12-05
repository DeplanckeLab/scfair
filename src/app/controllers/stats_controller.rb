class StatsController < ApplicationController
  # Statistics come from ASAP's scFAIR checks only.
  def index
    redirect_to compliance_stats_path
  end

  def compliance
    load_compliance_stats(include_all: false)
  end

  def compliance_all
    load_compliance_stats(include_all: true)
    render :compliance
  end

  def failing_check_datasets
    @column_key = params.require(:column_key)
    @group_id = params.require(:group_id)
    @field = params.require(:field)
    @title = params[:title].presence || @field
    @column_name = params[:column_name].presence || @column_key

    @failing_datasets = ::ComplianceCheckStats.failing_datasets(
      column_key: @column_key,
      group_id: @group_id,
      field: @field
    )

    render layout: false, formats: [:html]
  end

  private

  def load_compliance_stats(include_all:)
    stats = ::ComplianceCheck.stats_for_page(include_all: include_all)
    @include_all = include_all
    @columns = stats[:columns]
    @coverage = stats[:coverage]
    @checks = stats[:checks]
  end
end
