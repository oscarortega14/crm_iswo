# frozen_string_literal: true

# Cada 5 minutos: el asistente retoma los chats que pasó a un asesor y que
# nadie atendió en las horas de atención configuradas (AiAgent::HandoffResume).
class AiAgentHandoffResumeJob < ApplicationJob
  queue_as :integrations

  def perform
    ActsAsTenant.without_tenant do
      ids = Contact.kept.where(whatsapp_automation_pause_reason: "handoff").distinct.pluck(:tenant_id)
      Tenant.where(id: ids).find_each do |tenant|
        ActsAsTenant.with_tenant(tenant) { AiAgent::HandoffResume.call(tenant) }
      rescue StandardError => e
        Rails.logger.error("[AiAgentHandoffResumeJob] tenant=#{tenant.id}: #{e.class}: #{e.message}")
      end
    end
  end
end
