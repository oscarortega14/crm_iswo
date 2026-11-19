# frozen_string_literal: true

# Recordatorios de citas al cliente (AiAgent::AppointmentReminders), cada 5
# minutos, y el «¿qué te pareció?» tras las citas realizadas (RFC §5).
class AppointmentReminderJob < ApplicationJob
  queue_as :integrations

  def perform
    ActsAsTenant.without_tenant do
      upcoming = Appointment.status_scheduled.where(starts_at: Time.current..49.hours.from_now).distinct.pluck(:tenant_id)
      done = Appointment.status_completed.where(post_demo_followup_at: nil)
                        .where(ends_at: AiAgent::AppointmentReminders::POST_DEMO_MAX_AGE.ago..).distinct.pluck(:tenant_id)
      Tenant.where(id: upcoming | done).find_each do |tenant|
        ActsAsTenant.with_tenant(tenant) do
          reminders = AiAgent::AppointmentReminders.new(tenant)
          reminders.dispatch_due! if upcoming.include?(tenant.id)
          reminders.dispatch_post_demo! if done.include?(tenant.id)
        end
      rescue StandardError => e
        Rails.logger.error("[AppointmentReminderJob] tenant=#{tenant.id}: #{e.class}: #{e.message}")
      end
    end
  end
end
