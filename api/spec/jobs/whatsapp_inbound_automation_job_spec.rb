# frozen_string_literal: true

require "rails_helper"

RSpec.describe WhatsappInboundAutomationJob do
  let(:tenant)   { ActsAsTenant.current_tenant }
  let(:owner)    { create(:user, :consultant, tenant: tenant) }
  let(:contact)  { create(:contact, tenant: tenant, first_name: "María", phone_e164: "+593991112233", owner_user: owner) }
  let(:template) { create(:whatsapp_template, :opt_in_request, tenant: tenant) }
  let(:campaign) { create(:whatsapp_campaign, tenant: tenant, whatsapp_template: template, confirm_reply_body: "¡Gracias!") }
  let!(:recipient) do
    msg = create(:whatsapp_message, :sent, tenant: tenant, contact: contact, message_type: "template", automated: true,
                                           template_name: "optin", template_language: "es", created_at: 1.day.ago)
    create(:whatsapp_campaign_recipient, tenant: tenant, whatsapp_campaign: campaign, contact: contact,
                                         status: "sent", whatsapp_message: msg)
  end
  let!(:cloud_integration) do
    create(:ad_integration, :cloud, tenant: tenant, account_identifier: "+5731999999999",
                                    credentials: { "access_token" => "fake-access-token" })
  end

  around do |example|
    old_provider = ENV.delete("WHATSAPP_PROVIDER")
    example.run
  ensure
    ENV["WHATSAPP_PROVIDER"] = old_provider if old_provider
  end

  before do
    allow(WhatsappDeliveryJob).to receive(:perform_later)
    allow(AiAgent::Responder).to receive(:call)
    tenant.ai_agent_config.update!(enabled: true, business_info: "ISWO asesora certificaciones ISO.")
  end

  def reply(text)
    create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: text,
                                        from_number: "+593991112233", to_number: "+5731999999999")
  end

  it "«Sí» a la campaña: envía el «Mensaje al autorizar» y no llama al asistente" do
    described_class.perform_now(reply("Sí").id)
    expect(recipient.reload.confirm_reply_message&.body).to eq("¡Gracias!")
    expect(AiAgent::Responder).not_to have_received(:call)
  end

  it "«Sí» a una pregunta del asistente en plena conversación: responde el asistente, no el mensaje fijo" do
    reply("Hola, ¿de qué se trata?")
    create(:whatsapp_message, :outbound, tenant: tenant, contact: contact, automated: true,
                                         body: "Te ayudamos con ISO 9001. ¿Te gustaría agendar una reunión?")
    yes = reply("Sí")

    described_class.perform_now(yes.id)
    expect(recipient.reload.confirm_reply_message).to be_nil
    expect(AiAgent::Responder).to have_received(:call).with(message: yes)
  end

  describe "aviso al asesor (Notifications::WhatsappMessageNotifier)" do
    it "solo el «Sí» a la campaña se avisa como «autorizó WhatsApp»" do
      Notifications::WhatsappMessageNotifier.call(message: reply("Sí"))
      expect(Notification.where(user: owner).last.title).to include("autorizó WhatsApp")

      Notification.delete_all
      create(:whatsapp_message, :outbound, tenant: tenant, contact: contact, automated: true, body: "¿Agendamos?")
      Notifications::WhatsappMessageNotifier.call(message: reply("Sí"))
      expect(Notification.where(user: owner).last.title).to eq("Nuevo mensaje de WhatsApp")
    end
  end
end
