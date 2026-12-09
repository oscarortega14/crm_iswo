# frozen_string_literal: true

module Contacts
  # ==========================================================================
  # Contacts::PersonalDataEraser — supresión de datos personales (Ley 1581)
  # ==========================================================================
  # RFC-001 v2 del asistente §16: «derecho de supresión según la Ley 1581 de
  # 2012. Un opt-out también bloquea nuevas capturas de datos».
  #
  # Borra: conversaciones de WhatsApp, envíos de formularios de landings y lo
  # que el asistente IA anotó (acciones, notas de calificación). Anonimiza:
  # nombre, correo, documento, empresa, cargo, ciudad, notas, campos
  # personalizados y datos de contactos fusionados en él; título, descripción y campos de sus
  # oportunidades; textos libres del historial comercial; título y notas de
  # citas; correo en destinatarios de campañas.
  #
  # Conserva como constancia: el teléfono (cifrado) con la baja de WhatsApp y
  # de correo, para no volver a escribirle; cifras sin datos personales
  # (etapas, fechas, tokens del asistente) para no descuadrar los reportes.
  # Queda en Auditoría (contact.personal_data_erased) con los conteos.
  #
  # Fuera del CRM no se borra: eventos ya creados en Google Calendar y el
  # chat en el celular del cliente.
  # ==========================================================================
  class PersonalDataEraser
    ERASED_NAME = "Datos eliminados"
    # Claves del historial comercial sin datos personales.
    SAFE_LOG_KEYS = %w[
      from from_stage to to_stage from_stage_id to_stage_id stage_id pipeline_stage_id status temperature
      bant_score score trigger source origin owner_user_id from_owner to_owner merged_into_id
    ].freeze

    def self.call(contact:, actor:, ip_address: nil, user_agent: nil)
      new(contact, actor).call(ip_address: ip_address, user_agent: user_agent)
    end

    def initialize(contact, actor)
      @contact = contact
      @actor = actor
      @tenant = contact.tenant
    end

    def call(ip_address: nil, user_agent: nil)
      counts = {}
      ActiveRecord::Base.transaction do
        counts[:whatsapp_messages] = WhatsApp::ConversationEraser.call(WhatsappMessage.where(contact_id: @contact.id))
        counts[:landing_submissions] = LandingFormSubmission.where(contact_id: @contact.id).delete_all
        counts[:ai_agent_runs] = AiAgentRun.where(contact_id: @contact.id)
                                           .update_all(tool_calls: [], rating_note: nil, review_note: nil, error: nil)
        counts[:opportunities] = erase_opportunities
        Appointment.where(contact_id: @contact.id).update_all(title: "Cita", notes: nil)
        EmailCampaignRecipient.where(contact_id: @contact.id).find_each do |r|
          r.update_columns(email: "eliminado-#{r.id}@datos-eliminados.invalid")
        end
        erase_contact
      end
      AuditLogger.record!(tenant: @tenant, user: @actor, action: "contact.personal_data_erased",
                          entity_type: "Contact", entity_id: @contact.id, metadata: counts,
                          ip_address: ip_address, user_agent: user_agent)
      counts
    end

    private

    def erase_opportunities
      opportunities = Opportunity.unscoped.where(contact_id: @contact.id)
      opportunities.update_all(title: ERASED_NAME, description: nil, custom_fields: {}, close_reason: nil)
      OpportunityLog.where(opportunity_id: opportunities.select(:id)).find_each do |log|
        safe = (log.changes_data || {}).slice(*SAFE_LOG_KEYS)
        log.update_columns(changes_data: safe) if safe != log.changes_data
      end
      opportunities.count
    end

    def erase_contact
      now = Time.current
      @contact.update_columns(
        first_name: ERASED_NAME, last_name: nil, email: nil, document_id_ciphertext: nil, document_id_bidx: nil,
        company_name: nil, job_title: nil, city: nil, notes: nil, custom_fields: {}, merged_data_ciphertext: nil,
        origins: Array(@contact.origins).map { |o| o.slice("kind", "at") },
        source_label: nil, data_consent_at: nil, data_consent_source: nil,
        whatsapp_opt_in_at: nil, whatsapp_opt_out_at: @contact.whatsapp_opt_out_at || now,
        whatsapp_opt_out_source: @contact.whatsapp_opt_out_source || "manual",
        email_opt_out_at: @contact.email_opt_out_at || now, email_opt_out_source: @contact.email_opt_out_source || "manual",
        whatsapp_automation_paused_at: @contact.whatsapp_automation_paused_at || now,
        whatsapp_automation_pause_reason: "manual",
        data_erased_at: now, discarded_at: @contact.discarded_at || now, updated_at: now
      )
      # Columna en claro de antes del cifrado (Fase 2), si todavía existe.
      Contact.where(id: @contact.id).update_all("document_id = NULL") if Contact.connection.column_exists?(:contacts, :document_id)
    end
  end
end
