# frozen_string_literal: true

require "csv"
require "roo"

module Contacts
  # ==========================================================================
  # Lee la base que sube cada empresa tal como la tenga y la deja como una
  # tabla: títulos + filas de texto. No asume un formato fijo:
  #   - CSV con «,», «;», tabulador o «|» (Excel en español guarda con «;»).
  #   - CSV en UTF-8 o en Windows-1252/Latin-1 (tildes y ñ de Excel en Windows).
  #   - Excel con varias hojas: usa la hoja cuyos títulos reconoce mejor.
  #   - Títulos que no están en la primera fila (logo, título del reporte…).
  #   - Sin títulos: deduce cada columna por sus valores (correo, celular…).
  # ==========================================================================
  class ImportFile
    class Error < StandardError; end

    Table = Struct.new(:headers, :rows, :header_row, :sheet_name, :suggestions, keyword_init: true) do
      # Número de fila en el archivo (1 = primera) de la fila de datos `idx`.
      def line_no(idx) = (header_row || 0) + idx + 1
    end

    SEPARATORS = [ ",", ";", "\t", "|" ].freeze
    HEADER_SCAN_ROWS = 10
    EXCEL_EXTS = %w[.xlsx .xls].freeze
    CSV_EXTS = %w[.csv .txt].freeze

    def self.read(io:, filename:) = new(io: io, filename: filename).read

    def initialize(io:, filename:)
      @io = io
      @filename = filename.to_s
    end

    # @return [Table]
    # @raise [Error] con un mensaje para el usuario
    def read
      ext = File.extname(@filename).downcase
      grids =
        if CSV_EXTS.include?(ext) then [ [ nil, csv_grid ] ]
        elsif EXCEL_EXTS.include?(ext) then excel_grids
        else
          raise Error, "Formato no admitido#{ext.presence ? " (#{ext})" : ""}. Usa Excel (.xlsx) o CSV (.csv)."
        end

      grids = grids.map { |name, grid| [ name, drop_blank_rows(grid) ] }.reject { |_, grid| grid.empty? }
      raise Error, "El archivo no tiene datos." if grids.empty?

      build_table(*best_sheet(grids))
    end

    private

    # Hoja con más títulos reconocidos; a igualdad, la primera.
    def best_sheet(grids)
      scored = grids.each_with_index.map do |(name, grid), i|
        row_idx, score = header_row_for(grid)
        [ name, grid, row_idx, score, i ]
      end
      best = scored.max_by { |_, _, _, score, i| [ score, -i ] }
      best[0..2]
    end

    # @return [Array(Integer|nil, Integer)] índice 0-based de la fila de títulos y su puntaje
    def header_row_for(grid)
      best_idx = nil
      best_score = 0
      grid.first(HEADER_SCAN_ROWS).each_with_index do |row, i|
        score = row.count { |cell| ImportColumns.standard_key(cell).present? }
        next unless score > best_score

        best_idx = i
        best_score = score
      end
      [ best_idx, best_score ]
    end

    def build_table(sheet_name, grid, header_idx)
      width = grid.map(&:size).max.to_i

      if header_idx
        raw_headers = grid[header_idx]
        data = grid[(header_idx + 1)..] || []
        headers = Array.new(width) { |j| raw_headers[j].to_s.gsub(/[[:space:]]+/, " ").strip.presence || "Columna #{column_letter(j)}" }
        suggestions = Array.new(width) { |j| ImportColumns.standard_key(raw_headers[j]) }
      else
        data = grid
        headers = Array.new(width) { |j| "Columna #{column_letter(j)}" }
        suggestions = ImportColumns.infer_from_values(data, width)
      end

      rows = data.map { |r| Array.new(width) { |j| r[j].to_s } }
      # Sin columna de apellidos, «Nombre» suele traer el nombre completo: se separa.
      unless suggestions.intersect?(%w[last_name full_name])
        suggestions = suggestions.map { |s| s == "first_name" ? "full_name" : s }
      end
      Table.new(headers: headers, rows: rows, header_row: header_idx && (header_idx + 1),
                sheet_name: sheet_name, suggestions: suggestions)
    end

    def drop_blank_rows(grid)
      # Quita filas vacías al final (Excel suele traer cientos) pero conserva las de
      # en medio para que el número de fila de los avisos coincida con el archivo.
      grid = grid.map { |row| row.map { |c| cell_to_string(c) } }
      grid.pop while grid.any? && grid.last.all?(&:blank?)
      grid
    end

    # ---- CSV -----------------------------------------------------------------

    def csv_grid
      raw = decode(@io.read.to_s)
      CSV.parse(raw, col_sep: detect_separator(raw), liberal_parsing: true)
    rescue CSV::MalformedCSVError => e
      raise Error, "No se pudo leer el CSV (#{e.message.truncate(80)}). Guárdalo de nuevo desde Excel o súbelo como .xlsx."
    end

    def decode(bytes)
      text = bytes.dup.force_encoding("UTF-8")
      text = bytes.dup.force_encoding("Windows-1252").encode("UTF-8", invalid: :replace, undef: :replace, replace: "") unless text.valid_encoding?
      text.sub(/\A﻿/, "")
    end

    # Separador que más se repite (fuera de comillas) en las primeras líneas.
    def detect_separator(text)
      sample = text.each_line.first(5).join.gsub(/"[^"]*"/, "")
      counts = SEPARATORS.index_with { |sep| sample.count(sep) }
      best, count = counts.max_by { |_, c| c }
      count.positive? ? best : ","
    end

    # ---- Excel ---------------------------------------------------------------

    def excel_grids
      path = @io.respond_to?(:path) ? @io.path : nil
      raise Error, "No se pudo leer el archivo temporal para Excel." if path.blank?

      ext = File.extname(@filename).downcase.delete(".").to_sym
      book = Roo::Spreadsheet.open(path, extension: ext)
      book.sheets.map do |name|
        sheet = book.sheet(name)
        last = sheet.last_row.to_i
        [ name, last.positive? ? (1..last).map { |i| sheet.row(i) } : [] ]
      end
    rescue Error
      raise
    rescue StandardError => e
      raise Error, "No se pudo abrir el Excel (#{e.class.name.demodulize}). Revisa que no tenga contraseña."
    end

    # Valor de celda → texto. Fechas en ISO (AAAA-MM-DD) para los campos tipo fecha.
    def cell_to_string(val)
      return "" if val.nil?
      return val.text.to_s.strip if val.respond_to?(:text) # Roo::Link: texto visible
      return val.to_i.to_s if val.is_a?(Float) && val == val.to_i # evita «3164068553.0»
      return val.to_date.iso8601 if val.is_a?(Date) || val.is_a?(DateTime) || val.is_a?(Time)

      val.to_s.strip
    end

    def column_letter(index)
      letters = +""
      n = index + 1
      while n.positive?
        n, r = (n - 1).divmod(26)
        letters.prepend((65 + r).chr)
      end
      letters
    end
  end
end
