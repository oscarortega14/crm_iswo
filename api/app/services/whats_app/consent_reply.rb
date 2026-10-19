# frozen_string_literal: true

module WhatsApp
  # ============================================================================
  # WhatsApp::ConsentReply — interpreta una respuesta entrante como sí/no
  # ============================================================================
  # Usado por WhatsappMessage al recibir un mensaje: decide si el texto (o el
  # botón de respuesta rápida, que llega como texto) es una negativa o una
  # autorización explícita. Deliberadamente conservador: solo reconoce
  # respuestas cortas y completas ("No", "No autorizo", "Stop"…), nunca
  # busca "no" dentro de una frase ("no sé, cuéntame más" → nil).
  #
  # Negativas explícitas sobre los mensajes ("No autorizo", "Stop", "Darme de
  # baja") cuentan siempre. Las genéricas ("No", "No gracias", "Cancelar")
  # solo si responden a una campaña (answering_campaign): en una conversación
  # con el asistente o un asesor, "No" responde a una pregunta, no es una baja.
  # ============================================================================
  module ConsentReply
    module_function

    EXPLICIT_OPT_OUT = [
      "no autorizo", "no lo autorizo", "no me escriban", "no me escribas", "no me escriba",
      "stop", "baja", "darme de baja", "unsubscribe"
    ].to_set.freeze

    GENERIC_OPT_OUT = [
      "no", "no acepto", "no gracias", "no quiero", "no me interesa", "no deseo",
      "parar", "detener", "cancelar"
    ].to_set.freeze

    OPT_OUT = (EXPLICIT_OPT_OUT + GENERIC_OPT_OUT).freeze

    OPT_IN = [
      "si", "si autorizo", "si lo autorizo", "autorizo", "si acepto", "acepto", "si claro", "claro que si"
    ].to_set.freeze

    # :opt_out, :opt_in o nil (respuesta que no es sobre consentimiento).
    # answering_campaign: false → una negativa genérica no es una baja.
    def classify(text, answering_campaign: true)
      normalized = normalize(text)
      return nil if normalized.blank?
      return :opt_out if EXPLICIT_OPT_OUT.include?(normalized)
      return :opt_out if answering_campaign && GENERIC_OPT_OUT.include?(normalized)
      return :opt_in  if OPT_IN.include?(normalized)

      nil
    end

    # "¡No, autorizo!" → "no autorizo" · "Sí 👍" → "si"
    def normalize(text)
      I18n.transliterate(text.to_s.unicode_normalize(:nfkc))
          .downcase
          .gsub(/[^a-z\s]/, " ")
          .squish
    end
  end
end
