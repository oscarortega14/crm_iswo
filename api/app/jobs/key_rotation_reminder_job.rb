# frozen_string_literal: true

# Aviso semanal de claves por rotar (AiAgent::KeyRotations, RFC §16): a los
# 11 meses de la última rotación registrada, al responsable de seguridad.
class KeyRotationReminderJob < ApplicationJob
  queue_as :low

  def perform
    ActsAsTenant.without_tenant do
      Tenant.where("settings -> 'ai_agent' ? 'key_rotations'").find_each do |tenant|
        ActsAsTenant.with_tenant(tenant) { AiAgent::KeyRotations.new(tenant).notify_due! }
      rescue StandardError => e
        Rails.logger.error("[KeyRotationReminderJob] tenant=#{tenant.id}: #{e.class}: #{e.message}")
      end
    end
  end
end
