# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::ClaimGuard — filtro de frases absolutas en la salida del asistente
  # ==========================================================================
  # Validación comercial del 19/11/2026 (RFC-001 v2 del asistente §18, regla
  # operativa 2 y 3): no usar «garantizado», «100 %», «sin costos ocultos» o
  # «ilimitado» fuera de un alcance aprobado, ni prometer la certificación o
  # cifras de retorno de inversión. Como AiAgent::PriceGuard, no depende de que
  # el modelo siga las instrucciones.
  #
  # Una frase pasa si su expresión también está en la información aprobada
  # (información del negocio, preguntas frecuentes, proceso comercial,
  # objeciones aprobadas): p. ej. «usuarios y sedes ilimitados, según el alcance
  # contratado». Lo que dirección no aprobó nunca pasa, aunque esté escrito ahí:
  # «ilimitado» junto a almacenamiento o documentos, prometer la certificación.
  # Las negaciones («no garantizamos la certificación») sí se envían.
  # ==========================================================================
  class ClaimGuard
    Finding = Struct.new(:phrases, :sentence, keyword_init: true)

    CLAIMS = {
      "garantizado" => /\bgarantiz\w*|\bgarant[ií]as?\b/i,
      "100 %" => /\b100\s*(?:%|por\s*ciento)|\bcien\s+por\s+ciento\b/i,
      "sin costos ocultos" => /\bsin\s+(?:costos?|cargos?|cobros?)\s+ocult[oa]s?\b/i,
      "ilimitado" => /\bilimitad[oa]s?\b/i,
      "retorno de inversión" => /\bretorno\s+(?:de|sobre)\s+(?:la\s+|tu\s+)?inversi[oó]n\b|\bROI\b/,
      "soporte en tiempo real" => /\ben\s+tiempo\s+real\b/i
    }.freeze
    # Nunca se aprueban: dirección los excluyó expresamente.
    ALWAYS_BLOCKED = {
      "certificación asegurada" =>
        /\b(?:asegur\w*|garantiz\w*|obtendr[aá]\w*|lograr[aá]\w*|conseguir[aá]\w*)\s+(?:\w+\s+){0,2}certificaci[oó]n\b|
         \bte\s+(?:vas\s+a\s+)?certifica(?:s|r[aá]s)?\b/xi,
      "almacenamiento ilimitado" =>
        /\b(?:almacenamiento|documentos|espacio)\b[^.!?\n]*\bilimitad[oa]s?\b|\bilimitad[oa]s?\b[^.!?\n]*\b(?:almacenamiento|documentos|espacio)\b/i
    }.freeze
    NEGATION = /\b(?:no|ni|nunca|tampoco|jam[aá]s)\b(?:\s+\S+){0,3}\s*\z/i
    SENTENCE_BREAK = /(?<=[.!?…])\s+|\n+/

    # @return [Finding, nil] las expresiones no aprobadas y la primera frase donde aparecen
    def self.check(reply, approved:)
      new(approved: approved).check(reply)
    end

    def initialize(approved:)
      text = Array(approved).join("\n")
      @allowed = CLAIMS.select { |_label, pattern| text.match?(pattern) }.keys.to_set
    end

    def check(reply)
      found = reply.to_s.split(SENTENCE_BREAK).filter_map do |sentence|
        labels = blocked_in(sentence)
        [ sentence.strip, labels ] if labels.any?
      end
      return nil if found.empty?

      Finding.new(phrases: found.flat_map(&:last).uniq, sentence: found.first.first)
    end

    private

    def blocked_in(sentence)
      always = ALWAYS_BLOCKED.select { |_label, pattern| affirmed?(sentence, pattern) }.keys
      claims = CLAIMS.reject { |label, _| @allowed.include?(label) }
                     .select { |_label, pattern| affirmed?(sentence, pattern) }.keys
      always + claims
    end

    # Alguna aparición no va negada («no está garantizada», «ni ilimitado»).
    def affirmed?(sentence, pattern)
      sentence.to_enum(:scan, pattern).any? do
        before = sentence[0...Regexp.last_match.begin(0)]
        !before.match?(NEGATION)
      end
    end
  end
end
