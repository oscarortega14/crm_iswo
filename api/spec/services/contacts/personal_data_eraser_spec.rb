# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contacts::PersonalDataEraser do
  let(:tenant) { ActsAsTenant.current_tenant }
  let(:admin) { create(:user, :admin, tenant: tenant) }
  let(:contact) do
    create(:contact, tenant: tenant, first_name: "Laura", last_name: "Gil", email: "laura@acme.com",
                     phone_e164: "+573005550001", company_name: "Acme", job_title: "Gerente", city: "Cali",
                     notes: "Llamar en la tarde", custom_fields: { "sector" => "Textil" },
                     data_consent_at: 1.day.ago, data_consent_source: "ai_agent",
                     origins: [ { "kind" => "meta", "label" => "Clic a WhatsApp: ISO", "ad_id" => "1", "at" => "2026-11-01T00:00:00Z" } ])
  end
  let(:pipeline) { create(:pipeline_with_stages, tenant: tenant) }
  let!(:opportunity) do
    create(:opportunity, :skip_bant_recalc, tenant: tenant, contact: contact, owner_user: admin, pipeline: pipeline,
                                            pipeline_stage: pipeline.pipeline_stages.first, title: "Laura Gil - ISO",
                                            description: "Quiere ISO", custom_fields: { "normas" => "ISO 9001" })
  end

  it "borra conversaciones y anotaciones, anonimiza al contacto y deja constancia con la baja" do
    message = create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Mi correo es laura@acme.com")
    run = AiAgentRun.create!(tenant: tenant, contact: contact, status: "replied", trigger_message: message,
                             input_tokens: 900, output_tokens: 40, rating_note: "Laura pidió precio",
                             tool_calls: [ { name: "guardar_datos_contacto", arguments: { correo: "laura@acme.com" } } ])
    opportunity.opportunity_logs.create!(tenant: tenant, action: "classify",
                                         changes_data: { temperature: "hot", source: "ai_agent", resumen: "Laura, Acme, ISO" })
    appointment = create(:appointment, tenant: tenant, contact: contact, title: "Demo con Laura", notes: "Acme")
    create(:landing_form_submission, tenant: tenant, contact: contact)
    recipient = create(:email_campaign_recipient, tenant: tenant, contact: contact, email: "laura@acme.com")

    counts = described_class.call(contact: contact, actor: admin)

    expect(counts).to include(whatsapp_messages: 1, landing_submissions: 1, ai_agent_runs: 1, opportunities: 1)
    expect(WhatsappMessage.where(contact_id: contact.id)).to be_empty
    expect(run.reload).to have_attributes(tool_calls: [], rating_note: nil, input_tokens: 900)
    c = Contact.unscoped.find(contact.id)
    expect(c).to have_attributes(first_name: "Datos eliminados", last_name: nil, email: nil, company_name: nil,
                                 job_title: nil, city: nil, notes: nil, custom_fields: {}, data_consent_at: nil)
    expect(c.data_erased_at).to be_present
    expect(c.discarded_at).to be_present
    expect(c.phone_e164).to eq("+573005550001") # constancia para respetar la baja
    expect(c.whatsapp_opted_out?).to be(true)
    expect(c.origins).to eq([ { "kind" => "meta", "at" => "2026-11-01T00:00:00Z" } ])
    expect(opportunity.reload).to have_attributes(title: "Datos eliminados", description: nil, custom_fields: {})
    expect(opportunity.opportunity_logs.find_by(action: "classify").changes_data)
      .to eq("temperature" => "hot", "source" => "ai_agent")
    expect(appointment.reload).to have_attributes(title: "Cita", notes: nil)
    expect(recipient.reload.email).to end_with("@datos-eliminados.invalid")
    event = AuditEvent.find_by!(action: "contact.personal_data_erased")
    expect(event).to have_attributes(user_id: admin.id, entity_id: contact.id)
    expect(event.metadata).to include("whatsapp_messages" => 1)
  end

  it "borra también los datos de contactos fusionados en él" do
    contact.update!(merged_data: [ { "contact_id" => 1, "fields" => { "email" => "otra@acme.com" } } ])

    described_class.call(contact: contact, actor: admin)

    c = Contact.unscoped.find(contact.id)
    expect(c[:merged_data_ciphertext]).to be_nil
    expect(c.merged_data_safe).to eq([])
  end
end
