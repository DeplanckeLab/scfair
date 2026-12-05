# An ontology release file loaded into ontology_terms (for browsing only; validation is
# ASAP's job). Rows come from db/seeds.rb; rake obo:download / obo:load_all use them.
class Ontology < ApplicationRecord
  DEFAULT_DIR = "/data/scfair/ontologies".freeze

  validates :key, presence: true, uniqueness: true
  validates :name, :url, presence: true

  default_scope { order(:position, :key) }

  def self.directory
    ENV.fetch("ONTOLOGY_DIR", DEFAULT_DIR)
  end

  # ONLY=pato,cl selects ontologies by key; all of them otherwise.
  def self.selected(only = ENV["ONLY"])
    keys = only.to_s.split(",").map(&:strip).reject(&:blank?)
    keys.any? ? where(key: keys) : all
  end

  def file_name
    "#{key}.obo"
  end

  def file_path(dir = self.class.directory)
    File.join(dir, file_name)
  end

  def repo_path
    git_path.presence || file_name
  end

  # Release recorded in the file header, e.g. "releases/2026-10-01/pato.obo"; files
  # without data-version (HsapDv, MmusDv) only carry a "date:" line.
  def self.read_data_version(path)
    date = nil
    File.foreach(path) do |line|
      break if line.start_with?("[")
      return Regexp.last_match(1).strip if line =~ /\Adata-version:\s*(.+)/
      date ||= Regexp.last_match(1).strip if line =~ /\Adate:\s*(.+)/
    end
    date && "date: #{date}"
  end
end
