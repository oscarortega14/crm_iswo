# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmailCampaigns::Dispatcher do
  let(:tenant)   { ActsAsTenant.current_tenant }
  let(:campaign) { create(:email_campaign, tenant: tenant, status: "running", batch_size: 2, started_at: Time.current) }

  before do
    verify_email_sender!(tenant, "reply_to" => "ventas@iswo.com.co")
    ses_client.stub_responses(:send_email, { message_id: "ses-msg-1" })
    ses_client.stub_responses(:get_account, { send_quota: { max_send_rate: 10.0 } })
    allow_any_instance_of(described_class).to receive(:wait)
  end

  def sent_to
    ses_requests(:send_email).map { |r| r[:params][:destination][:to_addresses].first }.uniq
  end

  def recipient(**attrs)
    contact = create(:contact, tenant: tenant, email: "c#{SecureRandom.hex(3)}@example.com", **attrs)
    create(:email_campaign_recipient, tenant: tenant, email_campaign: campaign, contact: contact, email: contact.email)
  end

  it "envía por SES desde el dominio del tenant con baja en un clic y etiquetas" do
    r = recipient(first_name: "Ana")
    described_class.call(campaign: campaign)

    params = ses_requests(:send_email).first[:params]
    expect(params[:from_email_address]).to eq('"ISWO" <info@iswo.com.co>')
    expect(params[:destination]).to eq(to_addresses: [ r.email ])
    expect(params[:reply_to_addresses]).to eq([ "ventas@iswo.com.co" ])
    expect(params.dig(:content, :simple, :subject, :data)).to eq("Hola Ana")
    headers = params.dig(:content, :simple, :headers).to_h { |h| [ h[:name], h[:value] ] }
    expect(headers["List-Unsubscribe"]).to match(%r{\A<http.+/api/v1/public/email/unsubscribe\?t=.+>\z})
    expect(headers["List-Unsubscribe-Post"]).to eq("List-Unsubscribe=One-Click")
    expect(params[:email_tags]).to include({ name: "recipient_id", value: r.id.to_s })

    expect(r.reload).to have_attributes(status: "sent", ses_message_id: "ses-msg-1")
    expect(campaign.reload).to have_attributes(sent_count: 1, status: "completed")
  end

  it "respeta el tamaño del lote y omite a quien se dio de baja" do
    opted_out = recipient(email_opt_out_at: Time.current, email_opt_out_source: "unsubscribe")
    3.times { recipient }
    described_class.call(campaign: campaign)

    expect(opted_out.reload).to have_attributes(status: "skipped", skip_reason: /baja/)
    expect(campaign.reload.email_campaign_recipients.status_pending.count).to eq(2)
    expect(campaign).to be_status_running
  end

  it "registra el fallo de SES sin detener el lote" do
    ses_client.stub_responses(:send_email, "MessageRejected")
    r = recipient
    described_class.call(campaign: campaign)
    expect(r.reload.status).to eq("failed")
    expect(campaign.reload.failed_count).to eq(1)
  end

  it "pausa la campaña si el dominio dejó de estar verificado" do
    verify_email_sender!(tenant, "status" => "failed")
    recipient
    expect(described_class.call(campaign: campaign)).to be(false)
    expect(campaign.reload).to be_status_paused
    expect(ses_requests(:send_email)).to be_empty
  end

  it "no despacha si otro proceso ya tiene el lote de la campaña (no duplica envíos)" do
    r = recipient
    other = ActiveRecord::Base.connection_pool.checkout
    key = other.quote("email_campaign_dispatch:#{campaign.id}")
    expect(other.select_value("SELECT pg_try_advisory_lock(hashtext(#{key}))")).to be(true)

    expect(described_class.call(campaign: campaign)).to be(false)
    expect(ses_requests(:send_email)).to be_empty
    expect(r.reload).to be_status_pending

    other.select_value("SELECT pg_advisory_unlock(hashtext(#{key}))")
    expect(described_class.call(campaign: campaign)).to be(true)
    expect(r.reload).to be_status_sent
  ensure
    ActiveRecord::Base.connection_pool.checkin(other) if other
  end

  it "libera el candado al terminar y vuelve a leer el estado de la campaña" do
    recipient
    campaign.update_columns(status: "paused")
    stale = EmailCampaign.find(campaign.id).tap { |c| c.status = "running" }
    expect(described_class.call(campaign: stale)).to be(false)
    expect(ses_requests(:send_email)).to be_empty

    # Otra sesión puede tomarlo: el candado se liberó (en la misma sesión es reentrante).
    other = ActiveRecord::Base.connection_pool.checkout
    key = other.quote("email_campaign_dispatch:#{campaign.id}")
    expect(other.select_value("SELECT pg_try_advisory_lock(hashtext(#{key}))")).to be(true)
    other.select_value("SELECT pg_advisory_unlock(hashtext(#{key}))")
  ensure
    ActiveRecord::Base.connection_pool.checkin(other) if other
  end

  describe "límites de SES" do
    it "si SES limita la velocidad corta el lote y deja los correos pendientes para la siguiente pasada" do
      ses_client.stub_responses(:send_email, "TooManyRequestsException")
      first, second = recipient, recipient
      expect(described_class.call(campaign: campaign)).to be(false)

      expect(sent_to).to eq([ first.email ])
      expect([ first.reload, second.reload ]).to all(be_status_pending)
      expect(campaign.reload).to have_attributes(status: "running", failed_count: 0)

      ses_client.stub_responses(:send_email, ->(_) { { message_id: SecureRandom.uuid } })
      described_class.call(campaign: campaign)
      expect([ first.reload, second.reload ]).to all(be_status_sent)
    end

    it "cuota diaria agotada: también reintenta después en vez de marcar fallido" do
      ses_client.stub_responses(:send_email, "LimitExceededException")
      r = recipient
      described_class.call(campaign: campaign)
      expect(r.reload).to be_status_pending
      expect(campaign.reload.failed_count).to eq(0)
    end

    it "si la cuenta de SES está pausada, pausa la campaña y avisa a quien la creó" do
      creator = create(:user, tenant: tenant, role: "manager")
      campaign.update!(created_by_user: creator)
      ses_client.stub_responses(:send_email, "SendingPausedException")
      r = recipient

      expect(described_class.call(campaign: campaign)).to be(false)
      expect(r.reload).to be_status_pending
      expect(campaign.reload).to be_status_paused
      notification = Notification.find_by!(user: creator, kind: "email_campaign_paused")
      expect(notification).to have_attributes(resource: campaign, title: /pausada/)
    end

    it "espera entre envíos según la cuota por segundo (80 %)" do
      ses_client.stub_responses(:send_email, ->(_) { { message_id: SecureRandom.uuid } })
      dispatcher = described_class.new(campaign: campaign)
      allow(dispatcher).to receive(:wait)
      2.times { recipient }
      dispatcher.call
      expect(dispatcher).to have_received(:wait).once.with(be_within(0.001).of(1.0 / 8))
    end

    it "con cuota baja reparte el lote para que cada pasada dure menos de un minuto" do
      stub_const("ENV", ENV.to_h.merge("SES_MAX_SEND_RATE" => "0.025")) # 0,02/s → 1 correo por pasada
      3.times { recipient }
      described_class.call(campaign: campaign)
      expect(ses_requests(:send_email).size).to eq(1)
      expect(campaign.reload.email_campaign_recipients.status_pending.count).to eq(2)
    end
  end

  it "no envía mientras se prepara la audiencia (en curso sin started_at)" do
    recipient
    campaign.update_columns(started_at: nil)
    expect(described_class.call(campaign: campaign)).to be(false)
    expect(ses_requests(:send_email)).to be_empty
    expect(campaign.reload).to be_status_running
  end
end
