# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::SecurityAlerts — incidentes del asistente (RFC-001 v2 §16)
  # ==========================================================================
  # Cada incidente queda como evento en Auditoría y avisa en la campana al
  # responsable de seguridad elegido en Ajustes (si no hay, a los admin). El
  # aviso se agrupa: el mismo tipo de incidente avisa como mucho una vez cada
  # NOTIFY_EVERY, y el evento de auditoría del mismo incidente (tipo y
  # contacto) una vez cada AUDIT_EVERY, para no llenar Auditoría en un pico.
  #   injection   — intento de manipulación («ignora tus instrucciones»…)
  #   rate_limit  — un número superó las respuestas por minuto
  #   spike       — pico de tráfico: más mensajes por minuto que el umbral
  # ==========================================================================
  class SecurityAlerts
    NOTIFY_EVERY = 30.minutes
    AUDIT_EVERY = 5.minutes
    TITLES = {
      "injection" => "Intento de manipulación al asistente IA",
      "rate_limit" => "Un número superó el límite de mensajes por minuto",
      "spike" => "Pico de tráfico en el asistente IA"
    }.freeze

    def initialize(tenant)
      @tenant = tenant
      @config = tenant.ai_agent_config
    end

    def record!(type, contact: nil, metadata: {}, body: nil)
      action = "ai_agent.#{type == "spike" ? "traffic_spike" : type}"
      entity = { entity_type: contact ? "Contact" : "Tenant", entity_id: contact&.id || @tenant.id }
      return if AuditEvent.where(tenant: @tenant, action: action, **entity, created_at: AUDIT_EVERY.ago..).exists?

      AuditLogger.record!(tenant: @tenant, user: nil, action: action, **entity, metadata: metadata)
      notify!(type, contact: contact, body: body)
    end

    # Solo el aviso (cuando el evento de auditoría ya lo registró otro).
    def notify!(type, contact: nil, body: nil)
      title = TITLES.fetch(type)
      return if Notification.where(tenant: @tenant, kind: "ai_agent_security", title: title,
                                   created_at: NOTIFY_EVERY.ago..).exists?

      recipients.each do |user|
        Notification.create!(tenant: @tenant, user: user, kind: "ai_agent_security", title: title,
                             resource: contact, body: body.to_s.truncate(300).presence)
      end
    end

    private

    def recipients
      owner = @config.security_owner
      owner ? [ owner ] : @tenant.users.active.where(role: "admin").to_a
    end
  end
end
