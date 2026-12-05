# Check the production bundle against gem-libraries.json: the Bundler that
# ships (Ruby's default gem), every gem with compiled code, and the version
# of each third-party library compiled into those gems. make_sbom.py lists
# what that file pins, so a bundle that differs stops the release build.
# Usage: gem-libraries.rb GEM_LIBRARIES_JSON (with BUNDLE_GEMFILE and BUNDLE_PATH set)
require "bundler"
require "json"
require "yaml"

pins = JSON.parse(File.read(ARGV.fetch(0)))
fail_with = ->(message) { abort("gem-libraries: #{message}") }

shipped = Bundler::VERSION
fail_with.("Bundler #{shipped} ships, #{pins.fetch("bundler")} is pinned") unless shipped == pins.fetch("bundler")
locked = Bundler.locked_gems.bundler_version.to_s
fail_with.("the lock file was bundled with #{locked}, Bundler #{shipped} ships") unless locked == shipped

specs = Bundler.definition.specs_for([:default]).reject(&:default_gem?)
key = ->(gem) { gem.platform.to_s == "ruby" ? "#{gem.name}@#{gem.version}" : "#{gem.name}@#{gem.version}-#{gem.platform}" }
code = specs.to_h do |gem|
  files = Dir.glob(File.join(gem.full_gem_path, "**", "*.{bundle,dylib}")).reject { |f| f.include?(".dSYM/") }
  [key.(gem), files]
end.reject { |_, files| files.empty? }
native = pins.fetch("native_gems")
fail_with.("gems with compiled code #{code.keys.sort} are not the pinned #{native.keys.sort}") unless code.keys.sort == native.keys.sort

contains = ->(files, needle) { files.any? { |f| File.binread(f).include?(needle) } }
native.each do |gem_key, libraries|
  gem = specs.find { |s| key.(s) == gem_key }
  files = code.fetch(gem_key)
  libraries.each do |library|
    name, version = library.fetch("name"), library.fetch("version")
    found = case name
            when "libxml2", "libxslt"
              require "nokogiri"
              Nokogiri::VERSION_INFO.fetch(name.delete_suffix("2")).fetch("loaded")
            when "zlib", "libiconv", "libgumbo"
              require "nokogiri"
              Nokogiri::VERSION_INFO.fetch("other_libraries").fetch(name)
            when "libpq"
              require "pg"
              number = PG.library_version
              "#{number / 10_000}.#{number % 10_000}"
            when "OpenSSL"
              version if contains.(files, "OpenSSL #{version} ") || contains.(files, "\0#{version}\0legacy\0")
            when "MIT Kerberos"
              version if contains.(files, "krb5-#{version}-final")
            when "libev"
              header = File.read(File.join(gem.full_gem_path, "ext/libev/ev.h"))
              "#{header[/EV_VERSION_MAJOR (\d+)/, 1]}.#{header[/EV_VERSION_MINOR (\d+)/, 1]}"
            else
              fail_with.("no check for #{name} in #{gem_key}")
            end
    fail_with.("#{gem_key} holds #{name} #{found.inspect}, #{version} is pinned") unless found == version
    next unless library["sha256"]

    sources = YAML.safe_load_file(File.join(gem.full_gem_path, "dependencies.yml"))
    recorded = sources.fetch(name).fetch("sha256")
    fail_with.("#{gem_key} records #{name} source #{recorded}") unless recorded == library["sha256"]
  end
end
puts "gem-libraries: Bundler #{shipped}, #{native.size} gems with compiled code, " \
     "#{native.values.sum(&:size)} bundled libraries match"
