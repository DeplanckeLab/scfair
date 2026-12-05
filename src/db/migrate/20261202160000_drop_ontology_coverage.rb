# Coverage statistics now come from ASAP's scFAIR checks (stats/compliance); the local
# ontology coverage table is no longer filled or shown.
class DropOntologyCoverage < ActiveRecord::Migration[8.0]
  def up
    drop_table :ontology_coverage
  end

  def down
    create_table :ontology_coverage, id: :uuid, default: -> { "uuid_generate_v4()" } do |t|
      t.uuid :source_id, null: false
      t.string :category
      t.integer :records_count, default: 0, null: false
      t.integer :relationships_count, default: 0, null: false
      t.integer :records_with_ontology_count, default: 0, null: false
      t.integer :records_missing_ontology_count, default: 0, null: false
      t.integer :parsing_issues_count, default: 0, null: false
      t.boolean :manually_curated, default: false, null: false
      t.timestamps
      t.index :category
      t.index [:source_id, :category], unique: true
      t.index :source_id
    end
  end
end
