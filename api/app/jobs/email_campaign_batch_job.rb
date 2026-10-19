# frozen_string_literal: true

# ============================================================================
# EmailCampaignBatchJob — inicia campañas programadas y despacha un lote por
# campaña "running" con la audiencia ya congelada (recurring, cada minuto).
# ============================================================================
class EmailCampaignBatchJob < ApplicationJob
  queue_as :integrations

  STUCK_AFTER = 10.minutes

  def perform
    ActsAsTenant.without_tenant do
      EmailCampaign.status_scheduled.where(scheduled_at: ..Time.current).find_each do |campaign|
        ActsAsTenant.with_tenant(campaign.tenant) { start_scheduled(campaign) }
      end

      # Respaldo: si el job que congela la audiencia se perdió o falló, se vuelve
      # a encolar (también si la pausaron mientras se preparaba).
      EmailCampaign.where(status: %w[running paused], started_at: nil, updated_at: ..STUCK_AFTER.ago)
                   .find_each do |campaign|
        EmailCampaignStartJob.perform_later(campaign.id)
      end

      EmailCampaign.status_running.where.not(started_at: nil).find_each do |campaign|
        ActsAsTenant.with_tenant(campaign.tenant) { EmailCampaigns::Dispatcher.call(campaign: campaign) }
      end
    end
  end

  private

  def start_scheduled(campaign)
    campaign.begin_start!
  rescue StandardError => e
    Rails.logger.error("[EmailCampaignBatchJob] no se pudo iniciar la campaña #{campaign.id}: #{e.message}")
  end
end
