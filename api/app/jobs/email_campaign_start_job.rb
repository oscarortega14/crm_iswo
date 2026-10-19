# frozen_string_literal: true

# ============================================================================
# EmailCampaignStartJob — congela la audiencia de una campaña lanzada
# ============================================================================
# Lo encola EmailCampaign#begin_start! (al lanzar o al llegar la hora de una
# programada) para no bloquear la petición con audiencias grandes. Idempotente:
# EmailCampaign#start! no hace nada si la audiencia ya se congeló o si otro
# job la está congelando.
# ============================================================================
class EmailCampaignStartJob < ApplicationJob
  queue_as :integrations

  def perform(campaign_id)
    campaign = ActsAsTenant.without_tenant { EmailCampaign.find_by(id: campaign_id) }
    return unless campaign

    ActsAsTenant.with_tenant(campaign.tenant) { campaign.start! }
  end
end
