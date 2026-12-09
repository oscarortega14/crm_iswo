# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::HandoffResume — el asistente retoma un chat que nadie atendió
  # ==========================================================================
  # Cuando el asistente pasa un chat a un asesor, el chat queda en pausa
  # (motivo «handoff»). Si en `handoff_resume_hours` horas de atención
  # (AiAgent::OfficeHours, Ajustes → Asistente IA) ningún asesor escribió:
  # - se quita la pausa (solo en horario de atención);
  # - si el cliente escribió durante la pausa (últimas 24 h, ventana de
  #   WhatsApp), el asistente responde su último mensaje; si no, no se le
  #   envía nada;
  # - el asesor recibe un aviso y queda el evento en Auditoría.
  # Pausas de un asesor o del botón «Pausar» no se tocan. 0 horas = nunca.
  # ==========================================================================
  class HandoffResume
    REPLY_WINDOW = 24.hours

    def self.call(tenant) = new(tenant).call

    def initialize(tenant)
      @tenant = tenant
      @config = tenant.ai_agent_config
      @hours = @config.limits["handoff_resume_hours"].to_i
      @office = OfficeHours.new(tenant)
    end

    # @return [Integer] chats retomados
    def call
      now = Time.current
      return 0 unless @config.active? && @hours.positive? && @office.open?(now)

      candidates(now).count do |contact|
        next false if @office.business_time_between(contact.whatsapp_automation_paused_at, now) < @hours.hours
        next false if advisor_replied?(contact)

        resume!(contact)
      end
    end

    private

    # En horas de reloj nunca es menos que en horas de atención: filtro rápido.
    def candidates(now)
      @tenant.contacts.kept.where(whatsapp_automation_pause_reason: "handoff")
             .where(whatsapp_automation_paused_at: ..(now - @hours.hours)).to_a
    end

    def advisor_replied?(contact)
      contact.whatsapp_messages.direction_out.where(automated: false)
             .where(created_at: contact.whatsapp_automation_paused_at..).exists?
    end

    def resume!(contact)
      paused_at = contact.whatsapp_automation_paused_at
      # Solo si nadie la cambió mientras tanto (un asesor que escribe, «Pausar»…).
      changed = Contact.where(id: contact.id, whatsapp_automation_pause_reason: "handoff",
                              whatsapp_automation_paused_at: paused_at)
                       .update_all(whatsapp_automation_paused_at: nil, whatsapp_automation_pause_reason: nil,
                                   updated_at: Time.current)
      return false unless changed == 1

      pending = pending_message(contact, paused_at)
      WhatsappInboundAutomationJob.perform_later(pending.id) if pending
      AuditLogger.record!(tenant: @tenant, user: nil, action: "ai_agent.handoff_resumed", entity_type: "Contact",
                          entity_id: contact.id,
                          metadata: { paused_at: paused_at.iso8601, hours: @hours, replying_to: pending&.id })
      notify(contact, replied: pending.present?)
      true
    end

    # Último mensaje del cliente durante la pausa, si sigue abierta la ventana de 24 h.
    def pending_message(contact, paused_at)
      contact.whatsapp_messages.direction_in.where(created_at: [ paused_at, REPLY_WINDOW.ago ].max..)
             .order(:id).last
    end

    def notify(contact, replied:)
      opportunity = contact.opportunities.kept.where.not(status: %w[won lost merged]).order(last_activity_at: :desc).first
      owner = opportunity&.owner_user || contact.owner_user
      users = owner ? [ owner ] : @tenant.users.where(role: %w[admin manager]).to_a
      hours = @hours == 1 ? "1 hora" : "#{@hours} horas"
      body = "Nadie le respondió en #{hours} de atención desde que el asistente lo pasó a un asesor. " \
             "#{replied ? 'El asistente le está respondiendo su último mensaje.' : 'El asistente le responderá cuando escriba.'} " \
             "Si prefieres atenderlo tú, escríbele o pausa el asistente en el chat."
      users.each do |user|
        Notification.create!(tenant: @tenant, user: user, kind: "ai_agent_handoff", resource: contact,
                             title: "El asistente retomó el chat de #{contact.display_name}", body: body)
      end
    end
  end
end
