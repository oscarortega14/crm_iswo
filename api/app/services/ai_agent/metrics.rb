# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::Metrics — métricas del piloto (RFC-001 v2 del asistente §14)
  # ==========================================================================
  # En la ventana (por defecto 30 días), solo lo que hizo el asistente:
  #   conversations  — contactos a los que respondió
  #   leads          — oportunidades que calificó, por temperatura actual
  #   demos          — citas que agendó (y cuántas ya se hicieron)
  #   handoffs       — conversaciones que pasó a un asesor
  #   referrals      — recomendados nuevos que registró
  #   consents       — autorizaciones de datos (Ley 1581) que registró
  #   opt_outs       — bajas de WhatsApp que registró
  #   handoffs_by_type — pasos a asesor por tipo (Tools::HANDOFF_TYPES, §9)
  #   ratings        — calificaciones de los asesores (correct/partial/incorrect)
  #   review_pending — preguntas sin respuesta y respuestas mal calificadas sin revisar (§17)
  #   errors_by_category — errores por categoría (§17) en la ventana y en la
  #                    anterior del mismo largo (reincidencia). Incluye los
  #                    precios bloqueados por el filtro (detección automática).
  #   response_time  — mediana y percentil 90 (ms) desde que llega el mensaje
  #                    hasta que sale la respuesta (§13: menos de 10 s)
  # ==========================================================================
  class Metrics
    def initialize(tenant, since: 30.days.ago)
      @tenant = tenant
      @since  = since
    end

    def call
      {
        conversations: runs.where(status: %w[replied handoff]).distinct.count(:contact_id),
        leads: leads_by_temperature,
        demos: demos.count,
        demos_completed: demos.status_completed.count,
        handoffs: runs.where(status: "handoff").count,
        handoffs_by_type: handoffs_by_type,
        response_time: response_time,
        ratings: AiAgentRun::RATINGS.index_with { |r| runs.where(rating: r).count },
        review_pending: @tenant.ai_agent_runs.review_queue.where(created_at: 90.days.ago..).count,
        errors_by_category: errors_by_category,
        injection_attempts: runs.where("tool_calls @> ?", [ { name: Responder::INJECTION_MARK } ].to_json).count,
        sensitive_masked: runs.where("tool_calls @> ?", [ { name: Responder::SENSITIVE_MARK } ].to_json).count,
        referrals: referrals,
        consents: @tenant.contacts.where(data_consent_source: "ai_agent", data_consent_at: @since..).count,
        opt_outs: @tenant.contacts.where(whatsapp_opt_out_source: "ai_agent", whatsapp_opt_out_at: @since..).count
      }
    end

    private

    def runs = @tenant.ai_agent_runs.where(created_at: @since..)

    def errors_by_category
      length = Time.current - @since
      current = category_counts(@since..)
      previous = category_counts((@since - length)...@since)
      (current.keys | previous.keys).index_with { |c| { current: current[c].to_i, previous: previous[c].to_i } }
    end

    def category_counts(window)
      scope = @tenant.ai_agent_runs.where(created_at: window)
      counts = scope.where.not(error_category: nil).group(:error_category).count
      blocked = scope.where(error_category: nil)
                     .where("tool_calls @> ?", [ { name: Responder::PRICE_GUARD } ].to_json).count
      counts["precio_fuera_de_base"] = counts["precio_fuera_de_base"].to_i + blocked if blocked.positive?
      counts
    end

    def leads_by_temperature
      classified = @tenant.opportunity_logs.where(action: "classify", created_at: @since..)
                          .where("changes_data ->> 'source' = ?", "ai_agent").select(:opportunity_id)
      counts = @tenant.opportunities.kept.where(id: classified).group(:temperature).count
      Tools::TEMPERATURES.index_with { |t| counts[t].to_i }
    end

    def handoffs_by_type
      runs.where("tool_calls @> ?", [ { name: "pasar_a_asesor" } ].to_json).filter_map(&:handoff_type).tally
    end

    def response_time
      median, p90 = runs.where.not(latency_ms: nil).pick(
        Arel.sql("percentile_cont(0.5) WITHIN GROUP (ORDER BY latency_ms)"),
        Arel.sql("percentile_cont(0.9) WITHIN GROUP (ORDER BY latency_ms)")
      )
      { median_ms: median&.round, p90_ms: p90&.round, samples: runs.where.not(latency_ms: nil).count }
    end

    def demos = @tenant.appointments.where(source: "ai_agent", created_at: @since..)

    # Solo los que de verdad se crearon (no «ya está en el CRM» ni datos faltantes).
    def referrals
      runs.where("tool_calls @> ?", [ { name: "registrar_referido" } ].to_json).pluck(:tool_calls).sum do |calls|
        calls.count { |c| c["name"] == "registrar_referido" && c["result"].to_s.start_with?("Recomendación registrada:") }
      end
    end
  end
end
