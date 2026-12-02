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

    module_function

    # Yields [path below /site/, bytes] for each regular file under /site/
    # in the layer, in the layer's order. A whiteout file is skipped.
    def each_site_file(io, budget:, max_file_bytes:)
      stream = gzip?(io) ? Zlib::GzipReader.new(io) : io
      Gem::Package::TarReader.new(CountedStream.new(stream, budget)).each do |entry|
        budget.count_entry!
        path = entry.full_name.delete_prefix("./").delete_prefix("/")
        next unless entry.file? && path.start_with?(SITE_ROOT)
        relative = path.delete_prefix(SITE_ROOT)
        next if relative.empty? || File.basename(relative).start_with?(".wh.")
        if entry.header.size > max_file_bytes
          raise DeployFailure.new("image_invalid", "/site/#{relative} is over #{max_file_bytes} bytes")
        end
        yield relative, entry.read.to_s.b
      end
    rescue Zlib::Error, Gem::Package::TarInvalidError, ArgumentError, EOFError
      raise DeployFailure.new("image_invalid", "a layer is not a readable tar stream")
    end

    def gzip?(io)
      magic = io.read(2)
      io.rewind
      magic == "\x1f\x8b".b
    end
  end
end
