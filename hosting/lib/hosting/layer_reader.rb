require "rubygems/package"
require "zlib"

module Hosting
  # Reads a static site's files out of one image layer's tar stream as it
  # streams, gunzipping on the way, with caps on what one image may unpack
  # to: its decompressed bytes and its tar entries across every layer, and
  # each site file's size, read from the entry's header before any of its
  # bytes (gate 8 of the Hosted apps deploy gates). Nothing here calls AWS;
  # the registry adapter hands it each layer as a file.
  module LayerReader
    SITE_ROOT = "site/".freeze
    WHITEOUT = ".wh.".freeze
    OPAQUE = ".wh..wh..opq".freeze

    # What one image's layers may unpack to, all together.
    class Budget
      MAX_UNPACKED_BYTES = 1024**3
      MAX_ENTRIES = 100_000

      attr_reader :unpacked_bytes, :entries

      def initialize(max_unpacked_bytes: MAX_UNPACKED_BYTES, max_entries: MAX_ENTRIES)
        @max_unpacked_bytes = max_unpacked_bytes
        @max_entries = max_entries
        @unpacked_bytes = 0
        @entries = 0
      end

      def count_bytes!(count)
        @unpacked_bytes += count
        return unless @unpacked_bytes > @max_unpacked_bytes
        raise DeployFailure.new("image_invalid", "the image unpacks to more than #{@max_unpacked_bytes} bytes")
      end

      def count_entry!
        @entries += 1
        raise DeployFailure.new("image_invalid", "the image holds more than #{@max_entries} files") if @entries > @max_entries
      end
    end

    # The stream TarReader reads, counting every byte that comes out of it
    # against the budget. It cannot seek, so TarReader reads past the
    # entries it skips, and those bytes count too.
    class CountedStream
      CHUNK = 64 * 1024

      def initialize(io, budget)
        @io = io
        @budget = budget
        @pos = 0
      end

      attr_reader :pos

      def read(length = nil, buffer = nil)
        data = length ? counted(@io.read(length)) : read_rest
        return data if data.nil?
        buffer ? buffer.replace(data) : data
      end

      def readpartial(length, buffer = nil)
        data = read(length, buffer)
        raise EOFError if data.nil?
        data
      end

      def getc
        read(1)
      end

      def eof?
        @io.eof?
      end

      private

      # Counted chunk by chunk, so a stream past the budget stops while it
      # is read rather than after.
      def read_rest
        out = +"".b
        while (chunk = @io.read(CHUNK))
          out << counted(chunk)
        end
        out
      end

      def counted(data)
        return nil if data.nil?
        @budget.count_bytes!(data.bytesize)
        @pos += data.bytesize
        data
      end
    end

    # The merged site of an image's layers, built from the events
    # each_site_file yields. A whiteout or a replacement in a layer hides
    # only what lower layers hold; the layer's own entries are never hidden
    # by it, whatever their order in the tar (OCI image spec, layer
    # changesets). Paths are relative to /site/; "" is the whole site.
    class Overlay
      attr_reader :files, :bytes

      def initialize
        @files = {}
        @bytes = 0
        @current = {}
      end

      def count
        @files.length
      end

      # A new layer starts: what is stored so far is lower than what comes.
      def layer!
        @current = {}
      end

      def apply(event, path = nil, data = nil)
        case event
        when :layer then layer!
        when :file then put(path, data)
        when :remove then hide { |key| key == path || path.empty? || key.start_with?("#{path}/") }
        when :clear then hide { |key| path.empty? || key.start_with?("#{path}/") }
        when :dir then hide { |key| key == path }
        else raise ArgumentError, "unknown layer event #{event.inspect}"
        end
      end

      private

      def put(path, data)
        hide { |key| key == path || key.start_with?("#{path}/") }
        @bytes -= @files[path].bytesize if @files.key?(path)
        @files[path] = data
        @bytes += data.bytesize
        @current[path] = true
      end

      def hide
        @files.delete_if do |key, data|
          next false if @current.key?(key) || !yield(key)
          @bytes -= data.bytesize
          true
        end
      end
    end

    module_function

    # Yields the layer's events in its order, for the paths that reach the
    # site: [:file, path below /site/, bytes] for a regular file,
    # [:remove, path] where a whiteout or a non-directory entry hides what
    # a lower layer holds at the path and under it, [:clear, dir] where an
    # opaque whiteout hides what a lower layer holds under the directory,
    # and [:dir, path] where a directory hides a lower regular file at its
    # path. "" is the whole site. A whiteout file is never a :file.
    def each_site_file(io, budget:, max_file_bytes:)
      stream = gzip?(io) ? Zlib::GzipReader.new(io) : io
      Gem::Package::TarReader.new(CountedStream.new(stream, budget)).each do |entry|
        budget.count_entry!
        path = entry.full_name.delete_prefix("./").delete_prefix("/").delete_suffix("/")
        dir, _, name = path.rpartition("/")
        if name == OPAQUE
          relative = site_path(dir)
          yield :clear, relative if relative
        elsif name.start_with?(WHITEOUT)
          relative = site_path([dir, name.delete_prefix(WHITEOUT)].reject(&:empty?).join("/"))
          yield :remove, relative if relative
        elsif (relative = site_path(path))
          if entry.directory?
            yield :dir, relative unless relative.empty?
          elsif entry.file? && !relative.empty?
            if entry.header.size > max_file_bytes
              raise DeployFailure.new("image_invalid", "/site/#{relative} is over #{max_file_bytes} bytes")
            end
            yield :file, relative, entry.read.to_s.b
          else
            yield :remove, relative
          end
        end
      end
    rescue Zlib::Error, Gem::Package::TarInvalidError, ArgumentError, EOFError
      raise DeployFailure.new("image_invalid", "a layer is not a readable tar stream")
    end

    # The path below /site/ for an image path that is /site/ itself, below
    # it, or the image root (which holds it): "" for the whole site, nil
    # for a path that never reaches the site.
    def site_path(path)
      path = path.delete_prefix("./").delete_prefix("/").delete_suffix("/")
      return "" if path.empty? || path == "." || path == SITE_ROOT.chomp("/")
      path.start_with?(SITE_ROOT) ? path.delete_prefix(SITE_ROOT) : nil
    end

    def gzip?(io)
      magic = io.read(2)
      io.rewind
      magic == "\x1f\x8b".b
    end
  end
end
