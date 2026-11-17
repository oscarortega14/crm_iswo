# frozen_string_literal: true

# ============================================================================
# DataRetentionJob — borra conversaciones de WhatsApp vencidas
# ============================================================================
# RFC-001 v2 del asistente §16 (retención, Ley 1581). Solo en tenants con
# plazo configurado en Ajustes → General (settings.data_retention.
# conversation_days); por defecto no hay plazo y no borra nada.
# Borra mensajes más viejos que el plazo y lo que el asistente anotó de esas
# respuestas (acciones y notas; quedan las cifras de tokens y estados).
# Queda en Auditoría (data_retention.purge) con los conteos.
# ============================================================================
class DataRetentionJob < ApplicationJob
  queue_as :low

  BATCH = 1_000

  def perform
    ActsAsTenant.without_tenant do
      Tenant.where("(settings -> 'data_retention' ->> 'conversation_days') IS NOT NULL").find_each do |tenant|
        days = tenant.conversation_retention_days
        next unless days && days >= Tenant::RETENTION_MIN_DAYS

        ActsAsTenant.with_tenant(tenant) { purge(tenant, days.days.ago) }
      rescue StandardError => e
        Rails.logger.error("[DataRetentionJob] tenant=#{tenant.id} #{e.class}: #{e.message}")
      end
    end
  end

  private

  def purge(tenant, cutoff)
    messages = 0
    tenant.whatsapp_messages.where(created_at: ...cutoff).in_batches(of: BATCH) do |batch|
      messages += WhatsApp::ConversationEraser.call(batch)
    end
    runs = tenant.ai_agent_runs.where(created_at: ...cutoff).where.not(tool_calls: [])
                 .update_all(tool_calls: [], rating_note: nil, review_note: nil, error: nil)
    return if messages.zero? && runs.zero?

    AuditLogger.record!(tenant: tenant, user: nil, action: "data_retention.purge", entity_type: "Tenant",
                        entity_id: tenant.id,
                        metadata: { whatsapp_messages: messages, ai_agent_runs: runs, before: cutoff.iso8601 })
  end
end
