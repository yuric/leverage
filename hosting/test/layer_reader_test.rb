require_relative "test_helper"
require "aws-sdk-ecr"
require "stringio"
require "rubygems/package"
require "zlib"
require_relative "../lib/hosting/aws/registry"

# Gate 8: a layer streams through the reader with caps on what it unpacks
# to, and the registry adapter streams each layer to a file with a cap on
# its compressed size.
class LayerReaderTest < Minitest::Test
  FILE_CAP = 4 * 1024 * 1024

  def tar(entries)
    io = StringIO.new(+"".b)
    Gem::Package::TarWriter.new(io) do |writer|
      entries.each do |name, body|
        if body == :dir
          writer.mkdir(name, 0o755)
        elsif body == :link
          writer.add_symlink(name, "/etc/passwd", 0o777)
        else
          writer.add_file_simple(name, 0o644, body.bytesize) { |file| file.write(body) }
        end
      end
    end
    io.string
  end

  def gzip(bytes)
    out = StringIO.new(+"".b)
    writer = Zlib::GzipWriter.new(out)
    writer.write(bytes)
    writer.close
    out.string
  end

  def files(bytes, budget: Hosting::LayerReader::Budget.new, max_file_bytes: FILE_CAP)
    found = []
    Hosting::LayerReader.each_site_file(StringIO.new(bytes), budget: budget, max_file_bytes: max_file_bytes) { |*file| found << file }
    found
  end

  def refusal
    error = assert_raises(Hosting::DeployFailure) { yield }
    assert_equal "image_invalid", error.code
    error.message
  end

  def test_site_files_come_from_a_plain_or_gzipped_layer
    layer = tar([["site", :dir], ["site/index.html", "<h1>hi</h1>"], ["./site/css/a.css", "body{}"], ["etc/passwd", "root"],
                 ["site/.wh.old.html", ""]])
    expected = [[:file, "index.html", "<h1>hi</h1>"], [:file, "css/a.css", "body{}"], [:remove, "old.html"]]
    assert_equal expected, files(layer)
    assert_equal expected, files(gzip(layer))
  end

  def test_whiteouts_and_replacements_become_events
    layer = tar([["site/.wh..wh..opq", ""], ["site/img/.wh..wh..opq", ""], ["./.wh.site", ""], [".wh..wh..opq", ""],
                 [".wh.etc", ""], ["etc/.wh..wh..opq", ""], ["site/dir", :dir], ["site", :dir], ["site/link", :link]])
    assert_equal [[:clear, ""], [:clear, "img"], [:remove, ""], [:clear, ""], [:dir, "dir"], [:remove, "link"]], files(layer)
  end

  def merged(*layers)
    overlay = Hosting::LayerReader::Overlay.new
    layers.each do |layer|
      overlay.layer!
      files(tar(layer)).each { |event| overlay.apply(*event) }
    end
    overlay
  end

  def test_a_file_whited_out_in_an_upper_layer_is_not_published
    overlay = merged([["site/a.txt", "a"], ["site/b.txt", "b"]], [["site/.wh.a.txt", ""]])
    assert_equal({ "b.txt" => "b" }, overlay.files)
    assert_equal [1, 1], [overlay.count, overlay.bytes]
  end

  def test_a_whiteout_of_a_directory_hides_everything_under_it
    overlay = merged([["site/d/a.txt", "a"], ["site/d/e/b.txt", "b"], ["site/dd.txt", "c"]], [["site/.wh.d", ""]])
    assert_equal({ "dd.txt" => "c" }, overlay.files)
  end

  def test_an_opaque_directory_hides_the_lower_files_but_not_the_same_layers_even_before_its_marker
    overlay = merged([["site/d/old.txt", "o"], ["site/keep.txt", "k"]],
                     [["site/d/new.txt", "n"], ["site/d/.wh..wh..opq", ""]])
    assert_equal({ "keep.txt" => "k", "d/new.txt" => "n" }, overlay.files)
  end

  def test_a_root_whiteout_of_the_site_hides_the_whole_lower_site
    assert_equal({}, merged([["site/a.txt", "a"]], [[".wh.site", ""]]).files)
    assert_equal({ "n.txt" => "n" }, merged([["site/a.txt", "a"]], [["site/n.txt", "n"], [".wh.site", ""]]).files)
  end

  def test_a_root_or_site_opaque_marker_hides_the_whole_lower_site
    assert_equal({}, merged([["site/a.txt", "a"]], [[".wh..wh..opq", ""]]).files)
    assert_equal({}, merged([["site/a.txt", "a"]], [["site/.wh..wh..opq", ""]]).files)
  end

  def test_a_whiteout_never_hides_a_file_of_its_own_layer
    overlay = merged([["site/a.txt", "old"]], [["site/a.txt", "new"], ["site/.wh.a.txt", ""]])
    assert_equal({ "a.txt" => "new" }, overlay.files)
  end

  def test_an_upper_entry_replaces_what_is_below_its_path
    assert_equal({ "d" => "now a file" }, merged([["site/d/a.txt", "a"], ["site/d/e/b.txt", "b"]], [["site/d", "now a file"]]).files)
    assert_equal({}, merged([["site/d/a.txt", "a"]], [["site/d", :link]]).files)
    assert_equal({ "d/a.txt" => "a" }, merged([["site/d/a.txt", "a"]], [["site/d", :dir]]).files, "a directory keeps what is under it")
    assert_equal({}, merged([["site/d", "a file"]], [["site/d", :dir]]).files, "a directory hides a lower file at its path")
  end

  def test_a_replaced_file_counts_once_in_the_totals
    overlay = merged([["site/a.txt", "12345"]], [["site/a.txt", "123"]])
    assert_equal [1, 3], [overlay.count, overlay.bytes]
  end

  def test_a_gzip_bomb_stops_at_the_decompressed_cap
    bomb = gzip(tar([["filler.bin", "\0" * (8 * 1024 * 1024)], ["site/index.html", "x"]]))
    assert_operator bomb.bytesize, :<, 100_000, "small on the wire"
    budget = Hosting::LayerReader::Budget.new(max_unpacked_bytes: 1024 * 1024)
    assert_match(/unpacks to more than 1048576 bytes/, refusal { files(bomb, budget: budget) })
    assert_operator budget.unpacked_bytes, :<=, 1024 * 1024 + (64 * 1024), "stopped while reading, not after"
  end

  def test_the_cap_holds_across_an_images_layers
    budget = Hosting::LayerReader::Budget.new(max_unpacked_bytes: 20_000)
    layer = tar([["site/a.bin", "x" * 10_000]])
    files(layer, budget: budget)
    refusal { files(layer, budget: budget) }
  end

  def test_the_entry_count_is_capped
    many = tar((1..20).map { |n| ["other/#{n}", "x"] })
    assert_match(/more than 10 files/, refusal { files(many, budget: Hosting::LayerReader::Budget.new(max_entries: 10)) })
  end

  # A site file's size is read from its header, before any of its bytes.
  def test_a_site_file_over_the_cap_is_refused_before_it_is_read
    layer = tar([["site/big.bin", "x" * 2048]])
    budget = Hosting::LayerReader::Budget.new
    assert_match(%r{/site/big.bin is over 1024 bytes}, refusal { files(layer, budget: budget, max_file_bytes: 1024) })
    assert_equal 512, budget.unpacked_bytes, "only the header was read"
  end

  def test_a_layer_that_is_not_a_tar_stream_is_invalid
    refusal { files(gzip("not a tar stream at all" * 40)) }
    refusal { files("\x1f\x8b".b + "broken gzip") }
  end

  def test_the_compressed_download_is_capped_while_it_streams
    chunks = Array.new(10) { "y" * 1000 }
    read = []
    http = fake_http(chunks, read)
    refusal { Hosting::AwsAdapters::Registry.download("https://layer.example/l?sig=1", 4500, http: http) { flunk "never yielded" } }
    assert_equal 5, read.length, "stopped at the chunk past the cap"
    seen = nil
    Hosting::AwsAdapters::Registry.download("https://layer.example/l?sig=1", 10_000, http: fake_http(chunks, [])) { |file| seen = file.read }
    assert_equal "y" * 10_000, seen
    assert_equal [["layer.example", 443, true], "/l?sig=1"], http.calls
  end

  def test_the_registry_streams_each_layer_through_the_reader
    ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
    manifest = { "layers" => [{ "digest" => "sha256:#{"1" * 64}", "size" => 10, "mediaType" => "x" },
                              { "digest" => "sha256:#{"2" * 64}", "size" => 10, "mediaType" => "x" }] }
    ecr.stub_responses(:batch_get_image, { images: [{ image_manifest: JSON.generate(manifest) }] })
    ecr.stub_responses(:get_download_url_for_layer, ->(context) { { download_url: "https://layer.example/#{context.params[:layer_digest]}" } })
    layers = { "1" => gzip(tar([["site/index.html", "old"]])), "2" => tar([["site/index.html", "new"], ["site/a.txt", "a"]]) }
    download = lambda do |url, max_bytes, &block|
      assert_equal Hosting::AwsAdapters::Registry::MAX_LAYER_BYTES, max_bytes
      block.call(StringIO.new(layers.fetch(url[-1])))
    end
    registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: nil, account_id: "123456789012", region: "us-east-1",
                                                  push_role_arn: "arn", ecr_for_credentials: nil, download: download)
    found = []
    registry.site_files("aaaaaaaaaaaa", World::DIGEST, max_file_bytes: FILE_CAP) { |*event| found << event }
    assert_equal [[:layer], [:file, "index.html", "old"], [:layer], [:file, "index.html", "new"], [:file, "a.txt", "a"]], found

    manifest["layers"].first["size"] = Hosting::AwsAdapters::Registry::MAX_LAYER_BYTES + 1
    ecr.stub_responses(:batch_get_image, { images: [{ image_manifest: JSON.generate(manifest) }] })
    refusal { registry.site_files("aaaaaaaaaaaa", World::DIGEST, max_file_bytes: FILE_CAP) { flunk "nothing is read" } }
  end

  private

  # A stand-in for Net::HTTP that answers 200 with the chunks, recording
  # each one read.
  def fake_http(chunks, read)
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response.define_singleton_method(:read_body) { |&block| chunks.each { |chunk| read << chunk; block.call(chunk) } }
    connection = Object.new
    calls = []
    connection.define_singleton_method(:request_get) { |path, &block| calls << path; block.call(response) }
    http = Object.new
    http.define_singleton_method(:calls) { calls }
    http.define_singleton_method(:start) do |host, port, use_ssl:, **, &block|
      calls << [host, port, use_ssl]
      block.call(connection)
    end
    http
  end
end
