# frozen_string_literal: true

module QrReader
  module Formats
    module PDF
      # Stencil masks (/ImageMask) painted over other images of a page.
      #
      # Mixed raster content PDFs (scanner and "PDF compressor" output)
      # split a page into a low-resolution colour background (often a
      # JPEG) and bilevel masks (CCITT, JBIG2) painted over it in one
      # colour each. A code can then be readable only where the layers
      # meet: e.g. a blurry grey copy in the background with its light
      # modules cleaned by a near-white mask. For such pages the region of
      # each larger mask that lies on an earlier image is rendered at the
      # mask's resolution from all images of the page that reach into it,
      # in drawing order (masks in their fill colour), and yielded after
      # the page's own images. Only axis-aligned images are painted.
      module Compositor
        # Smallest mask (pixels per side) worth a composite.
        MIN_SIDE = 21
        # Least part of a mask's area that an earlier image must cover.
        MIN_UNDERLAY = 0.5
        # A mask lying (all but rounding) inside an already rendered region
        # gets no composite of its own; one that sticks out does, as a
        # code cut by the edge of a larger region is lost.
        COVERED = 0.999
        # Most pixels in a composite (larger masks are sampled down).
        MAX_CANVAS = 1 << 23
        WHITE = "\xFF".b.freeze
        NONZERO = /[^\x00]/n

        # An image as drawn: decoded +part+ (Image, RawJpeg or RawJpx),
        # page-space +box+ [x0, y0, x1, y1], and for stencil masks the
        # fill luminance.
        Layer = Struct.new(:source, :part, :box, :mask, :fill) do
          # The part as an Image (decoded once; false if undecodable).
          def image
            return @image unless @image.nil?

            @image = case part
                     when Image then part
                     when RawJpeg then JPEG.decode(part.data)
                     when RawJpx then part.decode
                     else false
                     end
          rescue Error
            @image = false
          end
        end

        class << self
          # Yields each composite as Image, info (without :page), smallest
          # region first; each is rendered only when its turn comes.
          # +drawn+: [ImageSource, decoded part] pairs of one page in
          # drawing order. Errors go to +failures+.
          def each(doc, drawn, failures)
            layers, masks = begin
              select(doc, drawn)
            rescue Error, *INTERNAL_ERRORS => e
              failures << e
              return
            end
            # (Errors of the caller's block are not rescued.)
            masks.reverse_each do |mask|
              image, info = begin
                render(layers, mask)
              rescue Error, *INTERNAL_ERRORS => e
                failures << e
                next
              end
              yield image, info
            end
            nil
          end

          private

          # [layers, masks to render (largest region first)].
          def select(doc, drawn)
            layers = drawn.filter_map { |source, part| layer(doc, source, part) }
            done = []
            candidates = layers.each_with_index.select do |l, _|
              l.mask && l.part.width >= MIN_SIDE && l.part.height >= MIN_SIDE
            end
            masks = candidates.sort_by { |l, i| [-area(l.box), i] }.filter_map do |mask, i|
              next if done.any? { |box| inside(mask.box, box) >= COVERED }
              next unless layers.first(i).any? { |under| inside(mask.box, under.box) >= MIN_UNDERLAY }

              done << mask.box
              mask
            end
            [layers, masks]
          end

          def layer(doc, source, part)
            ctm = source.ctm or return nil
            a, b, c, d, e, f = ctm
            return nil unless [a, b, c, d, e, f].all?(&:finite?)
            return nil unless a.abs > 1e-6 && d.abs > 1e-6 && b.abs <= a.abs * 1e-3 && c.abs <= d.abs * 1e-3

            box = [[e, e + a].min, [f, f + d].min, [e, e + a].max, [f, f + d].max]
            mask = doc.resolve(source.dict[:ImageMask]) == true
            Layer.new(source, part, box, mask, mask ? (source.fill || 0) : nil)
          end

          def area(box)
            (box[2] - box[0]) * (box[3] - box[1])
          end

          # Part of +box+'s area that lies inside +other+.
          def inside(box, other)
            w = [box[2], other[2]].min - [box[0], other[0]].max
            h = [box[3], other[3]].min - [box[1], other[1]].max
            return 0.0 unless w.positive? && h.positive?

            w * h / area(box)
          end

          def render(layers, mask)
            width = mask.part.width
            height = mask.part.height
            if width * height > MAX_CANVAS
              s = Math.sqrt(MAX_CANVAS.fdiv(width * height))
              width = [(width * s).floor, 1].max
              height = [(height * s).floor, 1].max
            end
            canvas = WHITE * (width * height)
            box = mask.box
            layers.each do |l|
              next unless inside(box, l.box).positive?

              image = l.image or next
              paint(canvas, width, height, box, l, image)
            end
            x0, y0, x1, y1 = box
            info = { name: mask.source.name, width: width, height: height, composite: true }
            info.merge!(Band.geometry([x1 - x0, 0.0, 0.0, y1 - y0, x0, y0], width, height))
            [Image.new(width, height, canvas), info]
          end

          # Paints +image+ (drawn as +layer+) onto the +width+ x +height+
          # canvas showing page region +box+ (nearest-neighbour sampling).
          def paint(canvas, width, height, box, layer, image)
            a, _, _, d, e, f = layer.source.ctm
            x0, y0, x1, y1 = box
            sx = (x1 - x0) / width
            sy = (y1 - y0) / height
            iw = image.width
            ih = image.height
            cols = Array.new(width) do |cx|
              u = (x0 + (cx + 0.5) * sx - e) / a
              u >= 0 && u < 1 ? [(u * iw).floor, iw - 1].min : nil
            end
            c0 = cols.index { |v| v } or return
            c1 = cols.rindex { |v| v }
            cols = cols[c0..c1]
            return if cols.include?(nil)

            n = cols.size
            fill = layer.fill&.chr&.b
            data = image.data
            last_row = nil
            seg = nil
            height.times do |cy|
              v = (y1 - (cy + 0.5) * sy - f) / d
              next unless v >= 0 && v < 1

              row = [((1 - v) * ih).floor, ih - 1].min
              unless row == last_row
                seg = data.byteslice(row * iw, iw).unpack("C*").values_at(*cols).pack("C*")
                last_row = row
              end
              off = cy * width + c0
              if fill
                stencil(canvas, off, seg, fill)
              else
                canvas.bytesplice(off, n, seg)
              end
            end
          end

          # Sets the canvas bytes from +off+ to +fill+ where the decoded
          # mask +seg+ is 0 (painted).
          def stencil(canvas, off, seg, fill)
            pos = 0
            while (start = seg.index("\x00".b, pos))
              stop = seg.index(NONZERO, start) || seg.bytesize
              canvas.bytesplice(off + start, stop - start, fill * (stop - start))
              pos = stop
            end
          end
        end
      end
    end
  end
end
