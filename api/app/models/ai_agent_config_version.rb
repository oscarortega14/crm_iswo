# frozen_string_literal: true

# ============================================================================
# AiAgentConfigVersion — versión de las instrucciones del asistente IA
# ============================================================================
# RFC-001 v2 del asistente §13 y §17: cada cambio de prompt o base de
# conocimiento queda versionado con fecha, responsable y motivo, y cada
# respuesta registra con qué versión se generó (AiAgentRun#config_version).
#
# Se crea una versión nueva solo si cambia el contenido
# (AiAgent::Config#version_content). Si el contenido cambió por fuera de la
# pantalla (consola, migración), la próxima respuesta crea la versión sin
# responsable.
# ============================================================================
class AiAgentConfigVersion < ApplicationRecord
  include TenantScoped

  belongs_to :tenant
  belongs_to :user, optional: true
  has_many :runs, class_name: "AiAgentRun", foreign_key: :config_version_id, inverse_of: :config_version,
                  dependent: :nullify

  validates :number, presence: true, uniqueness: { scope: :tenant_id }
  validates :reason, length: { maximum: 300 }

  scope :recent, -> { order(number: :desc) }

  # Versión vigente; la crea si no hay ninguna o si el contenido cambió.
  # @return [AiAgentConfigVersion]
  # La primera versión no lista campos cambiados: no hay con qué comparar.
  def self.record!(tenant, user: nil, reason: nil)
    ActsAsTenant.with_tenant(tenant) do
      content = tenant.ai_agent_config.version_content
      latest = recent.first
      return latest if latest && latest.content == content

      changed = latest ? content.keys.reject { |k| latest.content[k] == content[k] } : []
      create!(tenant: tenant, user: user, number: (latest&.number || 0) + 1, content: content,
              changed_fields: changed, reason: reason.to_s.strip.truncate(300).presence ||
                                               (latest ? nil : "Versión inicial"))
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
      # Dos respuestas a la vez crearon la misma versión: queda la primera.
      recent.first
    end
  end
end
