# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgentConfigVersion do
  let!(:tenant) { ActsAsTenant.current_tenant }

  it "solo crea versión cuando cambian las instrucciones, numerada por tenant" do
    first = described_class.record!(tenant)
    expect(first).to have_attributes(number: 1, changed_fields: [], reason: "Versión inicial")
    expect(described_class.record!(tenant)).to eq(first)

    tenant.ai_agent_config.update!(faq: "¿Demo? Sin costo.", pilot_numbers: [ "+573001112222" ])
    second = described_class.record!(tenant, reason: "  FAQ  ")
    expect(second).to have_attributes(number: 2, changed_fields: [ "faq" ], reason: "FAQ")
  end

  it "funciona sin tenant actual (p. ej. desde un job)" do
    ActsAsTenant.current_tenant = nil
    expect(described_class.record!(tenant).number).to eq(1)
  ensure
    ActsAsTenant.current_tenant = tenant
  end
end
