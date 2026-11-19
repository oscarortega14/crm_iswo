# frozen_string_literal: true

# Una corrida de las conversaciones de referencia del asistente IA contra el
# modelo real, lanzada desde Ajustes → Asistente IA (AiAgentEvalJob).
class AiAgentEvalRun < ApplicationRecord
  include TenantScoped

  STATUSES = %w[queued running done error].freeze
  # Una corrida que lleva más que esto «en curso» se da por caída (el worker
  # se reinició) y ya no bloquea lanzar otra.
  STALE_AFTER = 30.minutes

  belongs_to :tenant
  belongs_to :user, optional: true

  validates :status, inclusion: { in: STATUSES }
  validates :repeat, inclusion: { in: 1..3 }

  scope :recent, -> { order(created_at: :desc) }
  scope :in_progress, -> { where(status: %w[queued running]).where(created_at: STALE_AFTER.ago..) }

  def failed = total - passed
end
