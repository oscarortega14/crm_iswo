# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::WeeklyReview — revisión semanal del asistente (RFC-001 v2 §17)
  # ==========================================================================
  # «Revisión semanal de una muestra de conversaciones (por ejemplo, 30) con
  # métricas: tasa de transferencia, opt-out, conversión por etapa y objeciones
  # más frecuentes.» Últimos 7 días, solo chats que atendió el asistente:
  #   conversations  — contactos a los que respondió
  #   handoff_rate   — % de esas conversaciones que pasó a un asesor
  #   opt_out_rate   — % que pidió no recibir mensajes
  #   error_rate     — % de respuestas que fallaron (salud del sistema)
  #   stages         — en qué etapa están hoy sus oportunidades (y ganadas)
  #   objections     — cuántas conversaciones mencionaron cada objeción
  #   sample         — hasta 30 conversaciones al azar para leer (la misma
  #                    muestra toda la semana)
  # ==========================================================================
  class WeeklyReview
    WINDOW = 7.days
    SAMPLE_SIZE = 30
    # Formas habituales de cada objeción precargada (texto sin tildes ni mayúsculas).
    KEYWORDS = {
      "caro" => [ "caro", "costoso", "costosa", "muy alto", "presupuesto" ],
      "excel" => [ "excel" ],
      "otro_software" => [ "otro software", "otro sistema", "otra plataforma", "ya tenemos un software" ],
      "no_es_el_momento" => [ "no es el momento", "mas adelante", "ahora no", "el otro ano" ],
      "consultar" => [ "consultar", "consultarlo", "mi jefe", "gerencia" ]
    }.freeze

    def initialize(tenant, since: WINDOW.ago)
      @tenant = tenant
      @since = since
      @config = tenant.ai_agent_config
    end

    def call
      total = contact_ids.size
      {
        since: @since, conversations: total,
        handoff_rate: rate(runs.where(status: "handoff").distinct.count(:contact_id), total),
        opt_out_rate: rate(@tenant.contacts.where(id: contact_ids, whatsapp_opt_out_at: @since..).count, total),
        error_rate: rate(runs.where(status: "error").count, runs.where.not(status: "skipped").count),
        stages: stages, objections: objections, sample: sample
      }
    end

    private

    def runs = @tenant.ai_agent_runs.where(created_at: @since..)

    def contact_ids
      @contact_ids ||= runs.where(status: %w[replied handoff]).distinct.pluck(:contact_id)
    end

    def rate(part, total) = total.positive? ? (100.0 * part / total).round(1) : nil

    def stages
      opps = @tenant.opportunities.kept.where(contact_id: contact_ids).includes(:pipeline_stage)
      opps.group_by { |o| o.pipeline_stage&.name || "Sin etapa" }
          .map { |name, list| { stage: name, count: list.size, won: list.count { |o| o.status == "won" } } }
          .sort_by { |s| -s[:count] }
    end

    def objections
      texts = @tenant.whatsapp_messages.direction_in.where(contact_id: contact_ids, created_at: @since..)
                     .where.not(body: [ nil, "" ]).pluck(:contact_id, :body)
                     .map { |id, body| [ id, normalize(body) ] }
      @config.objections.filter_map do |o|
        words = KEYWORDS.fetch(o["key"], []) + [ normalize(o["trigger"]) ]
        contacts = texts.select { |_, body| words.any? { |w| w.present? && body.include?(w) } }.map(&:first).uniq
        { key: o["key"], trigger: o["trigger"], conversations: contacts.size } if contacts.any?
      end.sort_by { |o| -o[:conversations] }
    end

    def sample
      seed = "#{@tenant.id}-#{Date.current.cwyear}-#{Date.current.cweek}"
      order = ActiveRecord::Base.sanitize_sql_array([ "md5(contacts.id::text || ?)", seed ])
      ids = @tenant.contacts.where(id: contact_ids).order(Arel.sql(order)).limit(SAMPLE_SIZE).pluck(:id)
      by_contact = runs.where(contact_id: ids).group_by(&:contact_id)
      @tenant.contacts.where(id: ids).index_by(&:id).values_at(*ids).compact.map do |contact|
        list = by_contact[contact.id] || []
        { contact_id: contact.id.to_s, contact_name: contact.display_name, replies: list.size,
          handoff: list.any? { |r| r.status == "handoff" }, last_at: list.map(&:created_at).max,
          ratings: list.filter_map(&:rating).tally }
      end
    end

    def normalize(text) = I18n.transliterate(text.to_s).downcase.squish
  end
end
