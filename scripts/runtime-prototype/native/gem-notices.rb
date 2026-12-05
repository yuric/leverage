# Seal the license declarations and attribution locations of the production
# bundle. Usage: gem-notices.rb RUBY_LEGAL
#
# Each notice path is relative to the workspace app's Contents/Resources,
# where package.py copies BUNDLE_PATH to gems/ and the Ruby notices to
# Notices/. Bundler is a default gem: it ships inside Ruby without a license
# file of its own, so its attribution is its section of Ruby's LEGAL file.
require "bundler"
require "digest"
require "json"
require "pathname"

legal = File.read(ARGV.fetch(0))
gems_root = Pathname(ENV.fetch("BUNDLE_PATH")).realpath
NOTICE = /\A(?:BSDL|COPYING|COPYRIGHT|LEGAL|LICEN[CS]E|MIT-LICENSE|NOTICE|POSTGRES|README)/i

locked = File.readlines(Bundler.default_lockfile, chomp: true)
  .drop_while { |line| line != "CHECKSUMS" }.filter_map do |line|
    match = /\A  (.+) sha256=([0-9a-f]{64})\z/.match(line)
    [match[1], match[2]] if match
  end.to_h

inventory = Bundler.definition.specs_for([:default]).sort_by(&:full_name).map do |gem|
  if gem.default_gem?
    raise "Unexpected default gem #{gem.full_name}" unless gem.name == "bundler"
    raise "Bundler differs from the lock" unless gem.version.to_s == Bundler.locked_gems.bundler_version.to_s
    raise "Ruby LEGAL does not cover #{gem.full_name}" unless legal.include?("\n[lib/#{gem.name}]\n")

    expected = nil
    notices = ["Notices/Ruby-LEGAL"]
  else
    suffix = gem.platform.to_s == "ruby" ? "" : "-#{gem.platform}"
    expected = locked.fetch("#{gem.name} (#{gem.version}#{suffix})")
    archive = File.join(Bundler.bundle_path, "cache", "#{gem.full_name}.gem")
    raise "Archive checksum mismatch for #{gem.full_name}" unless Digest::SHA256.file(archive).hexdigest == expected

    folder = Pathname(gem.full_gem_path).realpath
    raise "Gem outside the bundle: #{gem.full_name}" unless folder.to_s.start_with?("#{gems_root}/")

    found = Dir.chdir(folder) do
      Dir.glob("**/*").select { |entry| File.file?(entry) && File.basename(entry).match?(NOTICE) }.sort
    end
    # Several gems grant their license only in a top-level README.
    if found.all? { |entry| File.basename(entry).match?(/\AREADME/i) } &&
        found.none? { |entry| !entry.include?("/") && File.read(folder / entry).match?(/^(?:#+|==)\s*LICEN[CS]E/i) }
      raise "No license text for #{gem.full_name}"
    end
    notices = found.map { |entry| File.join("gems", (folder / entry).relative_path_from(gems_root).to_s) }
  end
  raise "Missing license or attribution for #{gem.full_name}" if gem.licenses.empty? || notices.empty?

  { name: gem.full_name, licenses: gem.licenses, notice_files: notices, archive_sha256: expected }
end
puts JSON.pretty_generate(inventory)
