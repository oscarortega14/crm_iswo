# frozen_string_literal: true

module Opportunities
  # ==========================================================================
  # Opportunities::AiProfile — lo que sabe el asistente del lead (RFC §11)
  # ==========================================================================
  # RFC-001 v2 del asistente §11, campos mínimos del lead que no están en las
  # columnas de la oportunidad o del contacto. Se lee de la última
  # calificación del asistente (opportunity_logs action=classify, source
  # ai_agent), del contacto que lo recomendó y del anuncio o campaña de origen.
  # Solo en el detalle de la oportunidad (no en el tablero).
  # ==========================================================================
  class AiProfile
    FIELDS = %w[resumen necesidad urgencia presupuesto decisor intencion].freeze

    def self.call(opportunity) = new(opportunity).call

    def initialize(opportunity)
      @opportunity = opportunity
      @contact = opportunity.contact
    end

    def call
      log = @opportunity.opportunity_logs.where(action: "classify")
                        .where("changes_data ->> 'source' = 'ai_agent'").order(created_at: :desc).first
      data = log&.changes_data.to_h
      {
        classified_at: log&.created_at,
        summary: data["resumen"], need: data["necesidad"], urgency: data["urgencia"],
        budget: data["presupuesto"], decision_maker: data["decisor"], last_intent: data["intencion"],
        decision_date: @opportunity.expected_close_on,
        referrer: referrer, campaign: campaign
      }
    end

    private

    def referrer
      ref = @contact&.referred_by_contact
      ref && !ref.discarded? ? { id: ref.id.to_s, name: ref.display_name } : nil
    end

    # Campaña de Meta (formulario de lead), anuncio de Clic a WhatsApp o UTM.
    def campaign
      custom = @opportunity.custom_fields.to_h
      ad = first_ad
      name = custom["utm_campaign"].presence || ad&.headline || custom["meta_campaign_id"].presence&.then { |id| "Campaña #{id}" }
      return nil unless name || ad

      { name: name || "#{ad.kind_label.capitalize} #{ad.source_id}", url: ad&.source_url, ad_id: ad&.source_id }.compact
    end

    def first_ad
      return nil unless @contact

      message = @contact.whatsapp_messages.direction_in.where("raw_payload ? 'referral'").order(:created_at).first
      message && WhatsApp::AdReferral.from(message.raw_payload["referral"])
    end
  end
end
