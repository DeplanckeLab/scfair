# Replaces a dataset's facet associations (cell types, tissues, ...) from a list of
# { id:, label:, n_cells: } entries per category:
#
#   DatasetFacetAssigner.new(dataset).assign(CellType => [{ id: "CL:0000236", label: "B cell", n_cells: 812 }])
#
# No validation happens here: whether the metadata is correct (allowed ontologies,
# label/ID pairs, ...) is ASAP's scFAIR check. The local ontology tables are only used
# for browsing: an entry whose ID is a local ontology term is linked to it (and named
# after it); any other entry is kept by its label without ontology link, and a
# ParsingIssue records that it cannot be browsed in the ontology trees.
#
# Only the categories passed are touched. n_cells (nil when unknown) is stored on the join row.
class DatasetFacetAssigner
  SKIPPED_VALUES = %w[unknown na n/a nan --unspecified--].freeze

  attr_reader :warnings

  def initialize(dataset)
    @dataset = dataset
    @warnings = []
  end

  def assign(entries_by_category)
    entries_by_category.each do |category, entries|
      assign_category(category, Array(entries))
    end
    @warnings.empty?
  end

  private

  def assign_category(category, entries)
    raise ArgumentError, "Unknown facet category: #{category}" unless Dataset::ASSOCIATION_METHODS.key?(category)

    # Issues from a previous assignment of this category are superseded.
    @dataset.parsing_issues.where(resource: category.name).delete_all

    counts = {}
    entries.each do |entry|
      resolve(category, entry).each do |record|
        n = entry[:n_cells]
        previous = counts[record.id]
        counts[record.id] = n.nil? ? previous : (previous || 0) + n.to_i
      end
    end

    write_join_rows(category, counts)
  end

  # Returns the facet records an entry maps to (several for "ID1 || ID2" values).
  def resolve(category, entry)
    label = normalized_label(category, entry[:label].to_s.strip)
    raw_id = entry[:id].to_s.strip
    return [] if skipped?(raw_id) || (raw_id.blank? && (label.blank? || skipped?(label)))

    # Suspension types have no ontology: matched by lower-cased name.
    return [category.where(name: label.downcase).first_or_create!] if category == SuspensionType

    if raw_id.blank?
      # Reuse a record of the same name that is already linked to the ontology.
      linked = category.where(name: label).where.not(ontology_term_id: nil).first
      return [linked] if linked

      return [unlinked(category, label, nil, "No ontology identifier: shown by name, not browsable in the ontology")]
    end

    ids = raw_id.split(/\s*\|\|\s*/).reject(&:blank?).uniq
    labels = label.split(/\s*\|\|\s*/)
    ids.each_with_index.map do |id, idx|
      resolve_term(category, id, ids.size > 1 ? labels[idx].to_s.strip : label)
    end
  end

  def resolve_term(category, identifier, label)
    term = OntologyTerm.find_by(identifier: identifier) || OntologyTerm.find_by(identifier: standard_spelling(identifier))
    unless term
      return unlinked(category, label.presence || identifier, identifier,
                      "Term '#{identifier}' is not in the local ontologies: shown by name, not browsable")
    end

    category.where(ontology_term_id: term.id).first_or_create!(name: term.name.presence || label.presence || identifier)
  end

  def unlinked(category, name, identifier, message)
    @warnings << "#{message} (#{category.name} '#{name}', dataset #{@dataset.source_reference_id})"
    ParsingIssue.create!(
      dataset: @dataset,
      resource: category.name,
      value: name,
      external_reference_id: identifier,
      message: message,
      status: :pending
    )
    category.where(name: name, ontology_term_id: nil).first_or_create!
  end

  def write_join_rows(category, counts)
    association = Dataset::ASSOCIATION_METHODS.fetch(category)
    reflection = Dataset.reflect_on_association(association)
    table = reflection.join_table
    owner_key = reflection.foreign_key
    item_key = reflection.association_foreign_key

    connection = Dataset.connection
    connection.exec_delete(
      "DELETE FROM #{connection.quote_table_name(table)} " \
      "WHERE #{connection.quote_column_name(owner_key)} = #{connection.quote(@dataset.id)}"
    )

    if counts.any?
      rows = counts.map do |item_id, n_cells|
        "(#{connection.quote(@dataset.id)}, #{connection.quote(item_id)}, #{n_cells.nil? ? 'NULL' : Integer(n_cells)})"
      end
      connection.exec_insert(
        "INSERT INTO #{connection.quote_table_name(table)} " \
        "(#{connection.quote_column_name(owner_key)}, #{connection.quote_column_name(item_key)}, n_cells) " \
        "VALUES #{rows.join(', ')}"
      )
    end

    @dataset.association(association).reset
  end

  def normalized_label(category, label)
    category == Technology ? label.gsub(/\b10X\b/i, "10x") : label
  end

  # Other spellings of a CURIE seen in source files, for the lookup only (the ID is not
  # judged here): "CL_0000099" -> "CL:0000099", "NCBI:txid9606" -> "NCBITaxon:9606".
  def standard_spelling(identifier)
    identifier
      .sub(/\ANCBI:txid(\d+)\z/i, 'NCBITaxon:\1')
      .sub(/\A([A-Za-z][A-Za-z0-9]*)_(\w+)\z/, '\1:\2')
  end

  def skipped?(value)
    SKIPPED_VALUES.include?(value.to_s.strip.downcase)
  end
end
