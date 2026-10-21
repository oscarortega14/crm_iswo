# frozen_string_literal: true

# ============================================================================
# Appointment — cita agendada en el Google Calendar del tenant
# ============================================================================
# La crea el asistente IA (AiAgent::Scheduler) cuando el cliente elige un
# horario libre; puede cancelarse o reprogramarse por WhatsApp o desde el CRM.
# ============================================================================
class Appointment < ApplicationRecord
  include TenantScoped

  STATUSES = %w[scheduled canceled completed no_show].freeze
  SOURCES  = %w[ai_agent user].freeze

  belongs_to :tenant
  belongs_to :contact
  belongs_to :opportunity, optional: true
  belongs_to :owner_user, class_name: "User", optional: true
  belongs_to :staff_reminder, class_name: "Reminder", optional: true

  enum :status, STATUSES.zip(STATUSES).to_h, prefix: :status, default: "scheduled"

  validates :starts_at, :ends_at, presence: true
  validates :source, inclusion: { in: SOURCES }
  validate :ends_after_start

  scope :upcoming, -> { status_scheduled.where(starts_at: Time.current..).order(:starts_at) }

  before_create { self.booked_at ||= created_at || Time.current }

  # Recordatorios que de verdad se enviaron (no los omitidos).
  def reminders_sent
    client_reminders.reject { |_, data| data.is_a?(Hash) && data["skipped"] }
  end
  # Ya pasaron y nadie marcó si el cliente asistió.
  scope :awaiting_outcome, -> { status_scheduled.where(ends_at: ...Time.current).order(:starts_at) }
  scope :overlapping, ->(from, to) { status_scheduled.where("starts_at < ? AND ends_at > ?", to, from) }

  private

  def ends_after_start
    errors.add(:ends_at, "debe ser después del inicio") if starts_at && ends_at && ends_at <= starts_at
  end
end
