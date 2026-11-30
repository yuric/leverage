class ImaginariumCatalog::Jpeg
  MAX_DIMENSION = 2_048
  START = "\xFF\xD8".b.freeze
  END_MARKER = 0xd9
  SCAN_MARKER = 0xda
  MARKER_PREFIX = "\xFF".b.freeze
  FRAMES = [ 0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf ].freeze
  Frame = Struct.new(:marker, :width, :height, :sampling)

  def initialize(bytes)
    @bytes = bytes
  end

  # Check container structure and dimensions without decoding the image.
  def valid?
    return false unless @bytes.start_with?(START)

    cursor = START.bytesize
    frame = nil
    scanned = false
    while cursor < @bytes.bytesize
      marker, segment = marker_at(cursor)
      return scanned && segment == @bytes.bytesize if marker == END_MARKER
      return false unless marker && marker.between?(0xc0, 0xfe) && !(0xd0..0xd8).cover?(marker)

      length = @bytes.unpack1("n", offset: segment)
      return false unless length && length >= 2 && segment + length <= @bytes.bytesize - 2

      cursor = segment + length
      if FRAMES.include?(marker)
        return false if frame

        frame = read_frame(marker, segment, length)
        return false unless frame
      elsif marker == SCAN_MARKER
        minimum = minimum_scan_bytes(frame, segment, length)
        return false unless minimum

        cursor = end_of_scan(cursor, minimum)
        return false unless cursor

        scanned = true
      end
    end
    false
  end

  private

  def marker_at(cursor)
    return unless @bytes.getbyte(cursor) == 0xff

    cursor += 1 while @bytes.getbyte(cursor) == 0xff
    [ @bytes.getbyte(cursor), cursor + 1 ]
  end

  def read_frame(marker, segment, length)
    return if length < 8

    height, width = @bytes.unpack("n2", offset: segment + 3)
    components = @bytes.getbyte(segment + 7)
    return unless width.between?(1, MAX_DIMENSION) && height.between?(1, MAX_DIMENSION) &&
      components.between?(1, 4) && length == 8 + 3 * components

    sampling = {}
    components.times do |index|
      id, packed = @bytes.unpack("C2", offset: segment + 8 + 3 * index)
      horizontal, vertical = packed.divmod(16)
      return if sampling.key?(id) || !horizontal.between?(1, 4) || !vertical.between?(1, 4)

      sampling[id] = [ horizontal, vertical ]
    end
    Frame.new(marker, width, height, sampling)
  end

  def minimum_scan_bytes(frame, segment, length)
    return unless frame && length >= 8

    components = @bytes.getbyte(segment + 2)
    return unless components.between?(1, 4) && length == 6 + 2 * components

    ids = Array.new(components) { |index| @bytes.getbyte(segment + 3 + 2 * index) }
    return unless ids.uniq == ids && ids.all? { |id| frame.sampling.key?(id) }
    return 1 unless [ 0xc0, 0xc1 ].include?(frame.marker)

    # Each sequential Huffman-coded block needs at least a DC and an AC
    # symbol. Each symbol consumes at least one bit even for a flat image.
    # An interleaved scan carries all of a component's blocks per MCU.
    h_max, v_max = frame.sampling.values.transpose.map(&:max)
    if ids.one?
      horizontal, vertical = frame.sampling.fetch(ids.first)
      blocks = (frame.width * horizontal).ceildiv(8 * h_max) * (frame.height * vertical).ceildiv(8 * v_max)
    else
      units = frame.width.ceildiv(8 * h_max) * frame.height.ceildiv(8 * v_max)
      blocks = units * ids.sum { |id| frame.sampling.fetch(id).reduce(:*) }
    end
    blocks.ceildiv(4)
  end

  def end_of_scan(cursor, minimum)
    data_bytes = 0
    while (prefix = @bytes.index(MARKER_PREFIX, cursor))
      data_bytes += prefix - cursor
      marker, cursor = marker_at(prefix)
      case marker
      when 0 then data_bytes += 1 # Escaped 0xFF data byte.
      when 0xd0..0xd7 then next # Restart marker between coded blocks.
      else return data_bytes >= minimum ? prefix : nil
      end
    end
    nil
  end
end
