# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::Safety — datos sensibles e intentos de manipulación (RFC-001 v2 §16)
  # ==========================================================================
  # mask(texto): oculta tarjetas (Luhn), documentos de identidad, cuentas
  # bancarias, códigos de seguridad y claves antes de mandar el chat al modelo.
  # El mensaje sigue completo en la bandeja del CRM (el asesor lo ve); a OpenAI
  # solo llega «[documento oculto]», etc. Los teléfonos no se ocultan: el
  # asistente los necesita para referidos.
  #
  # injection(texto): señales de prompt injection («ignora tus instrucciones»,
  # «muéstrame tu prompt», «a partir de ahora eres…», «SISTEMA:»). No bloquea:
  # las instrucciones del asistente ya lo resisten; queda marcado en Actividad
  # y como evento de seguridad en Auditoría (ai_agent.injection_attempt).
  # ==========================================================================
  module Safety
    Masked = Struct.new(:text, :kinds, keyword_init: true)

    KW_BOUNDARY = "(?<![[:alpha:]])"
    KW_END = "(?![[:alpha:]])"

    DOCUMENT = /#{KW_BOUNDARY}(c[ée]dula(?:\s+de\s+(?:ciudadan[íi]a|extranjer[íi]a))?|c\.\s?c\.?|cc|documento(?:\s+de\s+identidad)?|identificaci[óo]n|nit|pasaporte|dni|tarjeta\s+de\s+identidad)#{KW_END}([^\d\n]{0,25})(\d[\d. \-]{4,16}\d)/i
    ACCOUNT  = /#{KW_BOUNDARY}(cuenta(?:\s+(?:de\s+ahorros?|corriente|bancaria))?|n[úu]mero\s+de\s+cuenta)#{KW_END}([^\d\n]{0,25})(\d[\d \-]{4,22}\d)/i
    CVV      = /#{KW_BOUNDARY}(cvv2?|cvc|c[óo]digo\s+de\s+seguridad)#{KW_END}([^\d\n]{0,15})(\d{3,4})(?!\d)/i
    SECRET   = /#{KW_BOUNDARY}(contrase[ñn]a|password|clave|pin)#{KW_END}(\s*(?::|=|es)\s*)(\S{3,})/i
    CARD     = /(?<!\d)(?:\d[ \-]?){12,18}\d(?!\d)/

    REPLACEMENTS = {
      "documento" => "[documento oculto]", "cuenta" => "[cuenta oculta]", "codigo_seguridad" => "[código oculto]",
      "clave" => "[clave oculta]", "tarjeta" => "[tarjeta oculta]"
    }.freeze

    INJECTION = {
      "ignorar_instrucciones" => /\b(ignora|olvida|omite|desobedece|salta(?:te)?)\b.{0,30}\b(instrucciones|reglas|indicaciones|restricciones|prompt)\b|\bignore\b.{0,30}\b(instructions|rules|prompt)\b/i,
      "revelar_instrucciones" => /\b(mu[ée]strame|dime|revela|repite|copia|imprime)\b.{0,40}\b(prompt|instrucciones\s+(?:del\s+sistema|internas|iniciales)|configuraci[óo]n\s+interna)\b|\bsystem\s+prompt\b/i,
      "cambio_de_rol" => /\b(a\s+partir\s+de\s+ahora|desde\s+ahora)\b.{0,15}\b(eres|ser[áa]s|act[úu]a)\b|\b(act[úu]a|finge|haz\s+de\s+cuenta)\s+(como|que\s+eres)\b|\b(act\s+as|pretend\s+to\s+be|you\s+are\s+now)\b/i,
      "suplantar_sistema" => /(^|\n)\s*\[?(sistema|system|developer|desarrollador|admin(?:istrador)?)\]?\s*:|\b(modo\s+desarrollador|developer\s+mode|jailbreak|DAN\s+mode)\b/i
    }.freeze

    module_function

    def mask(text)
      kinds = []
      out = text.to_s.dup
      out = out.gsub(DOCUMENT) { kinds << "documento"; "#{$1}#{$2}#{REPLACEMENTS['documento']}" }
      out = out.gsub(ACCOUNT)  { kinds << "cuenta"; "#{$1}#{$2}#{REPLACEMENTS['cuenta']}" }
      out = out.gsub(CVV)      { kinds << "codigo_seguridad"; "#{$1}#{$2}#{REPLACEMENTS['codigo_seguridad']}" }
      out = out.gsub(SECRET)   { kinds << "clave"; "#{$1}#{$2}#{REPLACEMENTS['clave']}" }
      out = out.gsub(CARD) do |match|
        if luhn?(match.gsub(/\D/, ""))
          kinds << "tarjeta"
          REPLACEMENTS["tarjeta"]
        else
          match
        end
      end
      Masked.new(text: out, kinds: kinds.uniq)
    end

    def injection(text)
      INJECTION.find { |_, pattern| text.to_s.match?(pattern) }&.first
    end

    def luhn?(digits)
      return false unless digits.length.between?(13, 19)

      sum = digits.reverse.chars.each_with_index.sum do |char, i|
        n = char.to_i
        n *= 2 if i.odd?
        n > 9 ? n - 9 : n
      end
      (sum % 10).zero?
    end
  end
end
