require "open3"
require "tmpdir"
require "fileutils"

# Download and load the ontologies listed in the ontologies table (filled by db/seeds.rb).
# ONTOLOGY_DIR (default /data/scfair/ontologies) is where the .obo files go; ONLY=pato,cl
# restricts a task to some ontologies.
namespace :obo do
  desc "Download the ontology .obo files listed in the ontologies table (ONLY=pato,cl, ONTOLOGY_DIR)"
  task download: :environment do
    dir = Ontology.directory
    FileUtils.mkdir_p(dir)
    failed = []

    Ontology.selected.each do |ontology|
      path = ontology.file_path(dir)
      tmp = "#{path}.part"
      source = obo_download_from_url(ontology.url, tmp) && ontology.url
      source ||= ontology.git_repo.present? && obo_download_from_git(ontology, tmp) && "github.com/#{ontology.git_repo}"

      if source && obo_valid_file?(tmp)
        File.rename(tmp, path)
        puts "OK   #{ontology.key.ljust(20)} #{Ontology.read_data_version(path) || 'no version'}  (#{source})"
      else
        FileUtils.rm_f(tmp)
        failed << ontology.key
        puts "FAIL #{ontology.key.ljust(20)} #{ontology.url}#{ontology.git_repo.present? ? " and github.com/#{ontology.git_repo}" : ''}"
      end
    end

    abort "obo:download failed for: #{failed.join(', ')}" if failed.any?
  end

  desc "Parse the downloaded ontology files in order and record their versions (ONLY=pato,cl, ONTOLOGY_DIR)"
  task load_all: :environment do
    Ontology.selected.each do |ontology|
      path = ontology.file_path
      abort "Missing #{path}: run rake obo:download first" unless File.exist?(path)

      puts "\n=== #{ontology.key} (#{path})"
      Rake::Task["obo:parse"].reenable
      Rake::Task["obo:parse"].invoke(path)
      ontology.update!(data_version: Ontology.read_data_version(path), loaded_at: Time.current)
    end
  end

  desc "Record the versions of ontology files already loaded, without parsing them again (ONLY=pato,cl)"
  task record_versions: :environment do
    Ontology.selected.each do |ontology|
      path = ontology.file_path
      next puts("skip #{ontology.key}: #{path} not found") unless File.exist?(path)

      ontology.update!(data_version: Ontology.read_data_version(path), loaded_at: File.mtime(path))
    end
    Rake::Task["obo:versions"].invoke
  end

  desc "List the ontologies and their loaded versions"
  task versions: :environment do
    Ontology.all.each do |ontology|
      puts "#{ontology.key.ljust(20)} #{(ontology.data_version || '-').ljust(60)} #{ontology.loaded_at&.to_date || 'not loaded'}"
    end
  end

  def obo_download_from_url(url, target)
    _out, err, status = Open3.capture3("curl", "-sSfL", "--retry", "3", "--connect-timeout", "30", "-o", target, url)
    warn "  #{url}: #{err.strip}" unless status.success?
    status.success?
  end

  # Shallow, blob-less clone of the repository, then checkout of the one file. Connections
  # to github.com from the server are intermittent, so each attempt is retried.
  def obo_download_from_git(ontology, target, attempts: 3)
    repo = "https://github.com/#{ontology.git_repo}.git"
    attempts.times do |attempt|
      Dir.mktmpdir("obo-git") do |tmp|
        _out, err, status = Open3.capture3("git", "clone", "-q", "--depth", "1", "--filter=blob:none", "--no-checkout", repo, tmp)
        _out, err, status = Open3.capture3("git", "-C", tmp, "checkout", "-q", "HEAD", "--", ontology.repo_path) if status.success?
        if status.success?
          FileUtils.mv(File.join(tmp, ontology.repo_path), target)
          return true
        end

        warn "  #{repo} #{ontology.repo_path} (attempt #{attempt + 1}/#{attempts}): #{err.strip}"
      end
      sleep 15 if attempt + 1 < attempts
    end
    false
  end

  def obo_valid_file?(path)
    File.exist?(path) && File.foreach(path).first.to_s.start_with?("format-version:")
  end
end
