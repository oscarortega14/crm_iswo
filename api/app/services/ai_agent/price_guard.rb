# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::PriceGuard — filtro de precios en la salida del asistente
  # ==========================================================================
  # RFC-001 v2 del asistente §6 y §16 (A.8.16): «filtrar salidas que contengan
  # precios o condiciones no presentes en la base aprobada». No depende de que
  # el modelo siga las instrucciones.
  #
  # En la respuesta busca montos con moneda ($, COP, USD, pesos, dólares,
  # millones) y porcentajes. Cada valor debe aparecer en la información
  # aprobada (información del negocio, preguntas frecuentes, proceso
  # comercial) o en lo que escribió el cliente (p. ej. su presupuesto). Allí se
  # aceptan también números sin moneda: «Plan anual 1.200.000».
  # «$1.200.000», «1,2 millones» y «1.200.000 pesos» son el mismo valor.
  # ==========================================================================
  class PriceGuard
    Finding = Struct.new(:values, :sentence, keyword_init: true)

    NUMBER = /\d+(?:[.,]\d+)*/
    SCALE  = /(?:mil(?:lones|l[oó]n)?|millones|mill[oó]n|mm|m\b|k\b)/i
    CURRENCY_WORD = /(?:pesos|cop|usd|d[oó]lares)\b/i
    # Monto con moneda: «$1.200.000», «US$ 300», «COP 500 mil», «2 millones»,
    # «350.000 pesos», «1,5 millones de pesos».
    MONEY = /
      (?:US\$|COP\s*\$?|USD|\$)\s*(?<n1>#{NUMBER})(?:\s*(?<s1>#{SCALE}))?
      | (?<n2>#{NUMBER})\s*(?<s2>#{SCALE})?\s*(?:de\s+)?#{CURRENCY_WORD}
      | (?<n3>#{NUMBER})\s*(?<s3>millones|mill[oó]n)\b
    /xi
    PERCENT = /(?<n>#{NUMBER})\s*(?:%|por\s*ciento)/i
    # Fuentes aprobadas y mensajes del cliente: cualquier número, con o sin moneda.
    ANY_NUMBER = /(?<n>#{NUMBER})(?:\s*(?<s>#{SCALE}))?/i
    SENTENCE_BREAK = /(?<=[.!?…])\s+|\n+/

    # @return [Finding, nil] los valores no aprobados y la frase donde aparecen
    def self.check(reply, approved:, client_texts: [])
      new(approved: approved, client_texts: client_texts).check(reply)
    end

    def initialize(approved:, client_texts:)
      @allowed = Array(approved).sum(Set.new) { |text| loose_values(text) } +
                 Array(client_texts).sum(Set.new) { |text| loose_values(text) }
    end

    def check(reply)
      text = reply.to_s
      found = strict_values(text).reject { |_raw, value| @allowed.include?(value) }
      return nil if found.empty?

      first = found.first.first
      sentence = text.split(SENTENCE_BREAK).find { |s| s.include?(first) } || text
      Finding.new(values: found.map(&:first).uniq, sentence: sentence.strip)
    end

    private

    # [[texto encontrado, valor numérico]] de montos con moneda y porcentajes.
    def strict_values(text)
      money = text.to_enum(:scan, MONEY).map do
        m = Regexp.last_match
        number, scale = m[:n1] ? [ m[:n1], m[:s1] ] : (m[:n2] ? [ m[:n2], m[:s2] ] : [ m[:n3], m[:s3] ])
        [ m[0].strip, amount(number, scale) ]
      end
      percents = text.to_enum(:scan, PERCENT).map do
        m = Regexp.last_match
        [ m[0].strip, amount(m[:n], nil) ]
      end
      (money + percents).reject { |_raw, value| value.nil? }
    end

    def loose_values(text)
      text.to_s.to_enum(:scan, ANY_NUMBER).filter_map do
        m = Regexp.last_match
        amount(m[:n], m[:s])
      end.to_set
    end

    # «1.200.000» → 1200000; «1,5» + millones → 1500000; «10» → 10.
    def amount(number, scale)
      value = parse_number(number)
      return nil unless value

      (value * multiplier(scale)).round(2)
    end

    def parse_number(str)
      s = str.to_s
      return s.delete(".,").to_f if s.match?(/\A\d{1,3}(?:[.,]\d{3})+\z/)
      return s.tr(",", ".").to_f if s.match?(/\A\d+[.,]\d{1,2}\z/)
      return s.to_f if s.match?(/\A\d+\z/)

      nil
    end

    def multiplier(scale)
      case scale.to_s.downcase
      when "mil", "k" then 1_000
      when "millones", "millón", "millon", "mm", "m" then 1_000_000
      else 1
      end
    end
  end
end
