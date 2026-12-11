#!/usr/bin/env ruby
# frozen_string_literal: true

# Regenerates writer_mrc_stencil.pdf, a mixed raster content page as "PDF
# compressors" write scanned QR bills:
#
#   bundle exec ruby test/fixtures/pdf/generate_mrc.rb
#
# Needs ImageMagick 7 (magick) for the JPEG. The page has
#
# * a low-resolution RGB background (2 px per module), blurred and stored as
#   a Flate-compressed JPEG (/Filter [/FlateDecode /DCTDecode]). Inside the
#   code its left half is a dark blob (light modules dark too); only the
#   right half shows the modules, light grey on dark grey;
# * a page-sized CCITT G4 stencil mask (/ImageMask) painted dark grey,
#   holding a few "text" bars; it covers the code except its bottom rows;
# * a CCITT G4 stencil mask over the code (4 px per module) painted
#   near-white: the light modules of the left half.
#
# No layer holds a readable code on its own; the page as drawn does.

$LOAD_PATH.unshift File.expand_path("../../../lib", __dir__)
$LOAD_PATH.unshift File.expand_path("../../support", __dir__)
require "open3"
require "tmpdir"
require "fileutils"
require "zlib"
require "qr_reader"
require "qr_test_helper"
require_relative "pdf_writer"
require_relative "../tiff/tiff_fixtures"

module MrcFixture
  # Synthetic Swiss QR bill payload (the sample QR-IBAN and reference of
  # the Swiss implementation guidelines, invented names).
  TEXT = ["SPC", "0200", "1", "CH4431999123000889012", "S", "Muster Kreditor AG", "Beispielweg", "1", "8000",
          "Zuerich", "CH", "", "", "", "", "", "", "", "120.00", "CHF", "S", "Muster Debitor", "Teststrasse",
          "2", "3000", "Bern", "CH", "QRR", "210000000003139471430009017", "Synthetic fixture", "EPD"].join("\r\n")
  QUIET = 4
  MARGIN = 40 # points around the code
  MODULE = 2 # points per module

  module_function

  def build(jpeg_of)
    matrix = QrTestHelper.rqr_matrix(TEXT, level: :m)
    n = matrix.width + 2 * QUIET
    page = n * MODULE + 2 * MARGIN
    inside = ->(mx, my) { mx >= QUIET && my >= QUIET && mx < n - QUIET && my < n - QUIET }
    dark = ->(mx, my) { inside.call(mx, my) && matrix.dark?(mx - QUIET, my - QUIET) }
    left = ->(mx) { mx < n / 2 }

    # Background, 1 px per point (2 per module), RGB.
    paper = [250, 248, 240]
    bg = Array.new(page * page) { paper }
    n.times do |my|
      n.times do |mx|
        next unless inside.call(mx, my)

        color = if dark.call(mx, my) || left.call(mx) then [70, 70, 80]
                else [205, 205, 200]
                end
        MODULE.times do |dy|
          MODULE.times { |dx| bg[(MARGIN + my * MODULE + dy) * page + MARGIN + mx * MODULE + dx] = color }
        end
      end
    end
    jpeg = jpeg_of.call(page, page, bg.flatten.pack("C*"))

    # Code mask: 4 px per module, painted (1) = light module of the left half.
    scale = 4 / MODULE
    side = n * 4
    code_rows = Array.new(side) do |y|
      Array.new(side) { |x| mx = x / 4; !dark.call(mx, y / 4) && left.call(mx) ? 1 : 0 }
    end

    # Text mask: 2 px per point over the page from the code's bottom rows
    # up; a few bars away from the code.
    text_bottom = MARGIN + (QUIET + 2) * MODULE # points
    tw = page * scale
    th = (page - text_bottom) * scale
    text_rows = Array.new(th) do |y|
      Array.new(tw) { |x| (y / 12).even? && y < 60 && x.between?(20, tw - 20) ? 1 : 0 }
    end

    w = PdfWriter.new
    background = w.image(width: page, height: page, data: Zlib::Deflate.deflate(jpeg), color_space: :DeviceRGB,
                         extra: { Filter: %i[FlateDecode DCTDecode] })
    text = stencil(w, text_rows)
    code = stencil(w, code_rows)
    content = <<~PDF
      q #{page} 0 0 #{page} 0 0 cm /Im0 Do Q
      0.141 g
      q #{page} 0 0 #{page - text_bottom} 0 #{text_bottom} cm /Im1 Do Q
      0.961 0.965 0.965 rg
      q #{n * MODULE} 0 0 #{n * MODULE} #{MARGIN} #{MARGIN} cm /Im2 Do Q
    PDF
    w.document([[content, { XObject: { Im0: background, Im1: text, Im2: code } }]], media_box: [0, 0, page, page])
  end

  def stencil(writer, rows)
    width = rows[0].size
    writer.image(width: width, height: rows.size, data: TiffFixtures::CcittEncoder.encode(rows, k: -1), bpc: 1,
                 color_space: nil,
                 extra: { Filter: :CCITTFaxDecode, ImageMask: true,
                          DecodeParms: { K: -1, Columns: width, Rows: rows.size } })
  end
end

if $PROGRAM_NAME == __FILE__
  Dir.mktmpdir("qr_reader_mrc") do |tmp|
    jpeg_of = lambda do |width, height, rgb|
      raw = File.join(tmp, "bg.rgb")
      out = File.join(tmp, "bg.jpg")
      File.binwrite(raw, rgb)
      cmd = ["magick", "-size", "#{width}x#{height}", "-depth", "8", "rgb:#{raw}", "-blur", "0x0.5",
             "-quality", "60", "-sampling-factor", "2x2", "-strip", out]
      output, status = Open3.capture2e(*cmd)
      raise "#{cmd.join(' ')} failed:\n#{output}" unless status.success?

      File.binread(out)
    end
    File.binwrite(File.join(__dir__, "writer_mrc_stencil.pdf"), MrcFixture.build(jpeg_of))
  end
end
