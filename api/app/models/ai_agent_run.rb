# frozen_string_literal: true

# Una respuesta del asistente IA de WhatsApp (ver AiAgent::Responder).
class AiAgentRun < ApplicationRecord
  include TenantScoped

  STATUSES = %w[replied handoff skipped error].freeze
  # Calificación del asesor (RFC-001 v2 del asistente §17).
  RATINGS = %w[correct partial incorrect].freeze
  # Categorías del RFC §17 y la severidad que se sugiere para cada una.
  ERROR_CATEGORIES = {
    "respuesta_incorrecta"   => "critica",
    "precio_fuera_de_base"   => "critica",
    "transferencia_fallida"  => "alta",
    "cita_fallida"           => "alta",
    "referido_duplicado"     => "alta",
    "objecion_sin_respuesta" => "media",
    "tono_inadecuado"        => "baja"
  }.freeze
  SEVERITIES = %w[critica alta media baja].freeze

  belongs_to :tenant
  belongs_to :contact
  belongs_to :trigger_message, class_name: "WhatsappMessage", optional: true
  belongs_to :reply_message,   class_name: "WhatsappMessage", optional: true, inverse_of: :ai_agent_reply_run
  belongs_to :config_version,  class_name: "AiAgentConfigVersion", optional: true, inverse_of: :runs
  belongs_to :rated_by,        class_name: "User", optional: true
  belongs_to :reviewed_by,     class_name: "User", optional: true

  validates :status, inclusion: { in: STATUSES }
  validates :rating, inclusion: { in: RATINGS }, allow_nil: true
  validates :error_category, inclusion: { in: ERROR_CATEGORIES.keys }, allow_nil: true
  validates :error_severity, inclusion: { in: SEVERITIES }, allow_nil: true

  scope :recent, -> { order(created_at: :desc) }

  # Cola de revisión semanal (§17): preguntas que el asistente no supo
  # responder (paso a asesor «sin_informacion») y respuestas que un asesor
  # calificó como parciales o incorrectas, aún sin revisar.
  scope :review_queue, lambda {
    where(reviewed_at: nil).where(
      "ai_agent_runs.rating IN ('partial', 'incorrect') OR ai_agent_runs.tool_calls @> ?",
      [ { name: "pasar_a_asesor", arguments: { tipo: "sin_informacion" } } ].to_json
    )
  }

  # Por qué está en la cola: sin_informacion, partial o incorrect.
  def review_reason
    return rating if %w[partial incorrect].include?(rating)

    "sin_informacion" if handoff_type == "sin_informacion"
  end

  # Tipo del paso a asesor (AiAgent::Tools::HANDOFF_TYPES); nil si no pasó.
  def handoff_type
    call = Array(tool_calls).reverse.find { |c| c["name"] == "pasar_a_asesor" && !c["blocked"] }
    return nil unless call

    AiAgent::Tools.handoff_type(call.dig("arguments", "tipo"))
  end
end
