# frozen_string_literal: true

require "test_helper"
require_relative "../fixtures/pdf/pdf_writer"
require_relative "../fixtures/pdf/generate_mrc"

# Stencil masks painted over other images (mixed raster content pages):
# the page region under such a mask is composited from all its layers.
class TestPdfComposite < Minitest::Test
  PDF = QrReader::Formats::PDF
  DIR = File.expand_path("../fixtures/pdf", __dir__)

  def stencil(writer, rows)
    width = rows[0].size
    data = rows.map { |row| [row.map { |painted| painted ? 0 : 1 }.join.ljust((width + 7) / 8 * 8, "1")].pack("B*") }
    writer.image(width: width, height: rows.size, data: data.join, bpc: 1, color_space: nil,
                 extra: { ImageMask: true })
  end

  # Regression: a QR bill page whose code exists only as the composite of a
  # Flate+DCT background and a near-white CCITT G4 stencil (and whose
  # page-sized text mask covers all but the code's bottom rows).
  def test_mrc_page_with_code_split_across_background_and_stencil
    bytes = File.binread(File.join(DIR, "writer_mrc_stencil.pdf"))
    plain = []
    composites = []
    PDF.each_image(bytes) { |image, info| (info[:composite] ? composites : plain) << [image, info] }

    assert_equal %w[Im0 Im1 Im2], plain.map { |_, info| info[:name] }
    plain.each { |image, info| assert_nil QrReader.decode(image), "#{info[:name]} alone holds no readable code" }
    # Smallest region first; the code mask gets its own composite although
    # the text mask's region covers 90 % of it.
    assert_equal %w[Im2 Im1], composites.map { |_, info| info[:name] }
    image, info = composites.first
    assert_equal [276, 276], [image.width, image.height]
    assert_equal({ page: 0, name: "Im2", width: 276, height: 276, composite: true, pixel_aspect: 1.0,
                   dpi: [144.0, 144.0] }, info)
    assert_equal MrcFixture::TEXT, QrReader.decode(image)
    assert_equal MrcFixture::TEXT, QrReader.decode(StringIO.new(bytes))
  end

  def test_composite_pixels_follow_painting_order_and_fill_colour
    w = PdfWriter.new
    background = w.image(width: 2, height: 2, data: [10, 20, 30, 40].pack("C*"), filter: :flate)
    checker = Array.new(24) { |y| Array.new(24) { |x| (x / 3 + y / 3).even? } }
    mask = stencil(w, checker)
    # The fill colour is 0.5 g when the mask is drawn (q/Q restores it).
    content = "q 48 0 0 48 0 0 cm /Bg Do Q 0.5 g q 1 g Q q 24 0 0 24 12 12 cm /M Do Q"
    pdf = w.document([[content, { XObject: { Bg: background, M: mask } }]])
    images = PDF.each_image(pdf).to_a

    assert_equal 3, images.size
    image, info = images.last
    assert info[:composite]
    assert_equal "M", info[:name]
    assert_equal [24, 24], [image.width, image.height]
    # Canvas pixels are 1 pt, background pixels 24 pt (top row 10 20):
    # the canvas's quadrants show one background pixel each.
    expected = Array.new(24) do |y|
      Array.new(24) { |x| checker[y][x] ? 128 : [[10, 20], [30, 40]][y / 12][x / 12] }
    end
    assert_equal expected.flatten, image.data.bytes
  end

  def test_masks_without_an_image_below_get_no_composite
    w = PdfWriter.new
    background = w.image(width: 2, height: 2, data: "\x80".b * 4, filter: :flate)
    mask = stencil(w, Array.new(30) { |y| Array.new(30) { |x| (x / 3 + y / 3).even? } })
    small = stencil(w, Array.new(8) { Array.new(8, true) })
    # The mask lies beside the image; the small one is below MIN_SIDE.
    content = "q 40 0 0 40 0 0 cm /Bg Do Q q 30 0 0 30 100 100 cm /M Do Q q 8 0 0 8 10 10 cm /S Do Q"
    pdf = w.document([[content, { XObject: { Bg: background, M: mask, S: small } }]])
    infos = PDF.each_image(pdf).map { |_, info| info }

    assert_equal %w[Bg M S], infos.map { |info| info[:name] }
    assert(infos.none? { |info| info[:composite] })
  end
end
