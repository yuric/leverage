require_relative "test_helper"

# The site unpacker's caps hold on the merged site, not on what the layers
# held one after another (gate 8).
class SiteUnpackerTest < Minitest::Test
  def setup
    @w = World.new
    @unpacker = Hosting::SiteUnpacker.new(@w.deps)
    @app_id = @w.grant(manifest: { "stack" => "static_site" }).last["app"]["app_id"]
  end

  def run_with(*layers)
    @w.registry.define_singleton_method(:site_files) do |*, **, &block|
      layers.each do |events|
        block.call(:layer)
        events.each { |event| block.call(*event) }
      end
    end
    @unpacker.run({ "app_id" => @app_id, "image_digest" => World::DIGEST, "prefix" => "sites/#{@app_id}/deploy_#{"a" * 26}/" })
  end

  def test_a_file_whited_out_in_an_upper_layer_is_not_written
    result = run_with([[:file, "a.html", "a"], [:file, "b.html", "b"]], [[:remove, "a.html"]])
    assert_equal({ "files" => 1, "bytes" => 1 }, result)
    assert_equal ["b.html"], @w.sites.objects.keys.map { |key| key.split("/").last }
  end

  def test_a_site_whited_out_whole_is_an_empty_site
    result = run_with([[:file, "a.html", "a"]], [[:remove, ""]])
    assert_equal "image_invalid", result["failure"]["code"]
    assert_match(%r{no files under /site/}, result["failure"]["message"])
  end

  def test_a_site_at_the_byte_cap_that_rewrites_a_file_still_passes
    chunk = Hosting::SiteUnpacker::MAX_FILE_BYTES
    full = Array.new(Hosting::SiteUnpacker::MAX_SITE_BYTES / chunk) { |n| [:file, "f#{n}.bin", "x" * chunk] }
    rest = Hosting::SiteUnpacker::MAX_SITE_BYTES - (chunk * full.length)
    full << [:file, "tail.bin", "y" * rest] if rest.positive?
    result = run_with(full, [[:file, "f0.bin", "z" * chunk]])
    assert_equal Hosting::SiteUnpacker::MAX_SITE_BYTES, result["bytes"]
  end

  def test_the_file_count_cap_counts_merged_files
    many = Array.new(Hosting::SiteUnpacker::MAX_FILES) { |n| [:file, "f#{n}.txt", "x"] }
    assert_equal Hosting::SiteUnpacker::MAX_FILES, run_with(many, [[:file, "f0.txt", "y"]])["files"]
    result = run_with(many, [[:file, "extra.txt", "y"]])
    assert_match(/more than 2000 files/, result["failure"]["message"])
  end

  def test_dot_files_are_never_published
    result = run_with([[:file, ".env", "s"], [:file, ".git/config", "s"], [:file, "index.html", "i"]])
    assert_equal 1, result["files"]
  end
end
