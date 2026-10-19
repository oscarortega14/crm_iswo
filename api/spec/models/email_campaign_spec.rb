# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmailCampaign do
  include ActiveJob::TestHelper

  let(:tenant) { ActsAsTenant.current_tenant }

  describe "#launch!" do
    it "no se lanza sin dominio verificado" do
      campaign = create(:email_campaign, tenant: tenant)
      expect { campaign.launch! }.to raise_error(ArgumentError, /verificar el dominio/)
    end

    context "con dominio verificado" do
      before { verify_email_sender!(tenant) }

      it "congela la audiencia: sin duplicados por correo y sin dados de baja ni eliminados" do
        a = create(:contact, tenant: tenant, email: "ana@example.com")
        create(:contact, tenant: tenant, email: "ANA@example.com", first_name: "Ana bis")
        create(:contact, tenant: tenant, email: "baja@example.com", email_opt_out_at: Time.current)
        create(:contact, tenant: tenant, email: nil)
        create(:contact, tenant: tenant, email: "borrado@example.com").discard

        campaign = create(:email_campaign, tenant: tenant)
        campaign.launch!

        # La petición solo la marca en curso; la audiencia se congela en segundo plano.
        expect(campaign.reload).to have_attributes(status: "running", started_at: nil, total_recipients: 0)
        expect(EmailCampaignStartJob).to have_been_enqueued.with(campaign.id)

        perform_enqueued_jobs
        expect(campaign.reload).to have_attributes(status: "running", total_recipients: 1)
        expect(campaign.started_at).to be_present
        expect(campaign.email_campaign_recipients.pluck(:email)).to eq([ "ana@example.com" ])
        expect(campaign.email_campaign_recipients.first.contact_id).to be_in([ a.id, a.id + 1 ])
      end

      it "con fecha futura queda programada y el job la inicia a la hora" do
        create(:contact, tenant: tenant, email: "ana@example.com")
        campaign = create(:email_campaign, tenant: tenant, scheduled_at: 1.hour.from_now)
        campaign.launch!
        expect(campaign.reload).to be_status_scheduled
        expect(campaign.total_recipients).to eq(0)

        travel_to(2.hours.from_now) do
          perform_enqueued_jobs { EmailCampaignBatchJob.perform_now }
          EmailCampaignBatchJob.perform_now
        end
        expect(campaign.reload.total_recipients).to eq(1)
        expect(ses_requests(:send_email).size).to eq(1)
      end

      it "filtra por origen del contacto (archivo importado), incluidos los orígenes de fusiones" do
        create(:contact, tenant: tenant, email: "a@example.com", source_kind: "import", source_label: "Excel: expo.xlsx")
        merged = create(:contact, tenant: tenant, email: "b@example.com", source_kind: "web", source_label: "Landing")
        merged.update_column(:origins, [ { "kind" => "web", "label" => "Landing" },
                                         { "kind" => "import", "label" => "Excel: expo.xlsx" } ])
        create(:contact, tenant: tenant, email: "c@example.com", source_kind: "web", source_label: "Landing")

        campaign = create(:email_campaign, tenant: tenant, audience_filters: { "contact_origin" => "Excel: expo.xlsx" })
        perform_enqueued_jobs { campaign.launch! }
        expect(campaign.email_campaign_recipients.pluck(:email)).to contain_exactly("a@example.com", "b@example.com")
      end

      it "filtra por etapa y origen del lead de las oportunidades" do
        pipeline = create(:pipeline_with_stages, tenant: tenant)
        stage    = pipeline.pipeline_stages.first
        source   = create(:lead_source, tenant: tenant, name: "Feria ISO", kind: "manual")
        inside   = create(:contact, tenant: tenant, email: "si@example.com")
        create(:opportunity, tenant: tenant, contact: inside, pipeline: pipeline, pipeline_stage: stage, lead_source: source)
        other = create(:contact, tenant: tenant, email: "no@example.com")
        create(:opportunity, tenant: tenant, contact: other, pipeline: pipeline, pipeline_stage: stage)

        campaign = create(:email_campaign, tenant: tenant,
                                           audience_filters: { "pipeline_stage_id" => stage.id, "lead_source_id" => source.id })
        perform_enqueued_jobs { campaign.launch! }
        expect(campaign.email_campaign_recipients.pluck(:email)).to eq([ "si@example.com" ])
      end

      it "asocia cada destinatario a su oportunidad con actividad más reciente" do
        contact = create(:contact, tenant: tenant, email: "ana@example.com")
        create(:opportunity, tenant: tenant, contact: contact, last_activity_at: 3.days.ago)
        recent = create(:opportunity, tenant: tenant, contact: contact, last_activity_at: 1.hour.ago)

        campaign = create(:email_campaign, tenant: tenant)
        perform_enqueued_jobs { campaign.launch! }
        expect(campaign.email_campaign_recipients.sole.opportunity_id).to eq(recent.id)
      end

      it "congela la audiencia una sola vez y no la congela si se canceló antes" do
        create(:contact, tenant: tenant, email: "ana@example.com")
        campaign = create(:email_campaign, tenant: tenant)
        campaign.launch!
        campaign.start!
        campaign.start!
        expect(campaign.email_campaign_recipients.count).to eq(1)

        other = create(:email_campaign, tenant: tenant)
        other.launch!
        other.cancel!
        perform_enqueued_jobs
        expect(other.reload.email_campaign_recipients).to be_empty
        expect(other.started_at).to be_nil
      end

      it "cancelar mientras se congela la audiencia no espera al job y omite a los destinatarios", :truncation do
        create(:contact, tenant: tenant, email: "ana@example.com")
        campaign = create(:email_campaign, tenant: tenant)
        campaign.launch!

        allow(campaign).to receive(:freeze_audience!).and_wrap_original do |original|
          original.call
          # Otra conexión (la petición «Cancelar»): con la fila bloqueada esperaría hasta el timeout.
          Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              conn.execute("SET lock_timeout = '2s'")
              conn.execute("UPDATE email_campaigns SET status = 'canceled' WHERE id = #{campaign.id}")
            end
          end.join
        end

        campaign.start!
        expect(campaign.reload).to be_status_canceled
        expect(campaign.email_campaign_recipients.pluck(:status, :skip_reason)).to eq([ [ "skipped", "campaña cancelada" ] ])
      end

      it "si la pausaron mientras se preparaba y el job se perdió, también se vuelve a encolar" do
        campaign = create(:email_campaign, tenant: tenant)
        campaign.launch!
        campaign.pause!
        clear_enqueued_jobs

        travel_to(15.minutes.from_now) { EmailCampaignBatchJob.perform_now }
        expect(EmailCampaignStartJob).to have_been_enqueued.with(campaign.id)
      end

      it "si el job de la audiencia se perdió, el job recurrente lo vuelve a encolar" do
        campaign = create(:email_campaign, tenant: tenant)
        campaign.launch!
        clear_enqueued_jobs

        EmailCampaignBatchJob.perform_now
        expect(EmailCampaignStartJob).not_to have_been_enqueued

        travel_to(15.minutes.from_now) { EmailCampaignBatchJob.perform_now }
        expect(EmailCampaignStartJob).to have_been_enqueued.with(campaign.id)
      end
    end
  end

  it "el HTML se limpia al guardar (sin scripts ni eventos)" do
    campaign = create(:email_campaign, tenant: tenant,
                                       body_html: %(<p onclick="x()">Hola</p><script>alert(1)</script><img src="https://x.test/a.png">))
    expect(campaign.body_html).to include("<p>Hola</p>", %(<img src="https://x.test/a.png">))
    expect(campaign.body_html).not_to include("script", "onclick")
  end

  it "#result_stats cuenta por resultado (clic > apertura; baja manda)" do
    campaign = create(:email_campaign, tenant: tenant, status: "running")
    create(:email_campaign_recipient, email_campaign: campaign, status: "delivered", opened_at: Time.current)
    create(:email_campaign_recipient, email_campaign: campaign, status: "delivered", clicked_at: Time.current)
    create(:email_campaign_recipient, email_campaign: campaign, status: "delivered", unsubscribed_at: Time.current)
    create(:email_campaign_recipient, email_campaign: campaign, status: "bounced")

    expect(campaign.result_stats).to include("opened" => 1, "clicked" => 1, "unsubscribed" => 1, "bounced" => 1,
                                             "total" => 4)
  end
end
