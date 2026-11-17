# frozen_string_literal: true

module WhatsApp
  # ==========================================================================
  # WhatsApp::AdReferral — de qué anuncio llegó un mensaje (Click-to-WhatsApp)
  # ==========================================================================
  # RFC-001 v2 del asistente §4 y §7 (campos «origen» y «campaña»). Cuando el
  # cliente escribe desde un anuncio de Meta con botón de WhatsApp, el primer
  # mensaje del webhook trae `referral`:
  #   { source_type: "ad"|"post", source_id, source_url, headline, body,
  #     media_type, image_url, ctwa_clid }
  # Se guarda tal cual en whatsapp_messages.raw_payload; aquí se lee.
  # ==========================================================================
  AdReferral = Struct.new(:source_id, :source_type, :headline, :body, :source_url, :ctwa_clid, keyword_init: true) do
    def self.from(raw)
      raw = raw.to_h.stringify_keys
      return nil if raw["source_id"].blank? && raw["headline"].blank? && raw["source_url"].blank?

      new(source_id: raw["source_id"].to_s.presence, source_type: raw["source_type"].to_s.presence,
          headline: raw["headline"].to_s.squish.truncate(120).presence, body: raw["body"].to_s.squish.truncate(300).presence,
          source_url: raw["source_url"].to_s.presence, ctwa_clid: raw["ctwa_clid"].to_s.presence)
    end

    # Último anuncio por el que escribió el contacto (30 días), o nil.
    def self.latest_for(contact)
      return nil if contact.nil? || contact.new_record?

      # El anuncio sirve de contexto mientras la conversación sea reciente.
      message = contact.whatsapp_messages.where(direction: "in", created_at: 30.days.ago..)
                       .where("raw_payload ? 'referral'").order(created_at: :desc).first
      message && from(message.raw_payload["referral"])
    end

    def kind_label = source_type == "post" ? "publicación" : "anuncio"

    # Etiqueta del origen en el contacto (filtros, exportación, reportes).
    def label
      "Clic a WhatsApp: #{headline || "#{kind_label} #{source_id}"}".truncate(120)
    end

    def details
      { "ad_id" => source_id, "ad_type" => source_type, "headline" => headline, "url" => source_url,
        "ctwa_clid" => ctwa_clid }.compact
    end
  end
end
