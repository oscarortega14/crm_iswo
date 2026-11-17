# frozen_string_literal: true

require "rails_helper"

RSpec.describe DataRetentionJob do
  let(:tenant) { ActsAsTenant.current_tenant }
  let(:contact) { create(:contact, tenant: tenant) }

  it "sin plazo configurado no borra nada" do
    create(:whatsapp_message, tenant: tenant, contact: contact, created_at: 3.years.ago)
    described_class.perform_now
    expect(WhatsappMessage.count).to eq(1)
  end

  it "con plazo borra los mensajes vencidos y lo anotado de esas respuestas, y lo registra" do
    tenant.update!(settings: tenant.settings.merge("data_retention" => { "conversation_days" => "90" }))
    old = create(:whatsapp_message, tenant: tenant, contact: contact, created_at: 100.days.ago)
    recent = create(:whatsapp_message, tenant: tenant, contact: contact, created_at: 10.days.ago)
    run = AiAgentRun.create!(tenant: tenant, contact: contact, status: "replied", trigger_message: old,
                             tool_calls: [ { name: "calificar_lead" } ], created_at: 100.days.ago)

    described_class.perform_now

    expect(WhatsappMessage.pluck(:id)).to eq([ recent.id ])
    expect(run.reload.tool_calls).to eq([])
    expect(AuditEvent.find_by!(action: "data_retention.purge").metadata).to include("whatsapp_messages" => 1, "ai_agent_runs" => 1)
  end

  it "el plazo mínimo es 30 días y 0 o vacío lo apaga" do
    tenant.update!(settings: tenant.settings.merge("data_retention" => { "conversation_days" => "7" }))
    expect(tenant.reload.conversation_retention_days).to eq(30)
    tenant.update!(settings: tenant.settings.merge("data_retention" => { "conversation_days" => "0" }))
    expect(tenant.reload.conversation_retention_days).to be_nil
  end
end
