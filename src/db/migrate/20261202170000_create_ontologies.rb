# The ontology files loaded into ontology_terms (used for browsing): where to download
# them, and which release is loaded. Filled by db/seeds.rb; see lib/tasks/obo.rake.
class CreateOntologies < ActiveRecord::Migration[8.0]
  def change
    create_table :ontologies, id: :uuid, default: -> { "uuid_generate_v4()" } do |t|
      t.string :key, null: false            # file name without .obo, e.g. "pato"
      t.string :name, null: false
      t.string :url, null: false            # official download URL (usually an OBO PURL)
      t.string :git_repo                    # GitHub "owner/repo" holding the file, used when url fails
      t.string :git_path                    # path of the file in git_repo (default: <key>.obo)
      t.integer :position, null: false, default: 0
      t.string :data_version                # "data-version:" header of the loaded file
      t.datetime :loaded_at
      t.timestamps
      t.index :key, unique: true
    end
  end
end
