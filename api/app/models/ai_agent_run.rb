# frozen_string_literal: true

# Una respuesta del asistente IA de WhatsApp (ver AiAgent::Responder).
class AiAgentRun < ApplicationRecord
  include TenantScoped

  STATUSES = %w[replied handoff skipped error].freeze

  belongs_to :tenant
  belongs_to :contact
  belongs_to :trigger_message, class_name: "WhatsappMessage", optional: true
  belongs_to :reply_message,   class_name: "WhatsappMessage", optional: true
  belongs_to :config_version,  class_name: "AiAgentConfigVersion", optional: true, inverse_of: :runs

  validates :status, inclusion: { in: STATUSES }

  scope :recent, -> { order(created_at: :desc) }

  # Tipo del paso a asesor (AiAgent::Tools::HANDOFF_TYPES); nil si no pasó.
  def handoff_type
    call = Array(tool_calls).reverse.find { |c| c["name"] == "pasar_a_asesor" && !c["blocked"] }
    return nil unless call

    AiAgent::Tools.handoff_type(call.dig("arguments", "tipo"))
  end
end
