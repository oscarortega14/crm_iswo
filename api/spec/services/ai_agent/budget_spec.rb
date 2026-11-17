# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgent::Budget do
  let(:tenant)  { ActsAsTenant.current_tenant }
  let(:admin)   { create(:user, :admin, tenant: tenant) }
  let(:contact) { create(:contact, tenant: tenant) }

  # 1 millón de tokens de entrada de gpt-4.1-mini = USD 0,40.
  def spend(usd, contact: self.contact, at: Time.current)
    AiAgentRun.create!(tenant: tenant, contact: contact, status: "replied", model: "gpt-4.1-mini",
                       input_tokens: (usd / 0.40 * 1_000_000).round, output_tokens: 0, created_at: at)
  end

  it "estima el costo con el precio del modelo" do
    expect(described_class.usd(1_000_000, 1_000_000, "gpt-4.1-mini-2025-04-14")).to be_within(0.001).of(2.0)
    expect(described_class.usd(1_000_000, 0, "modelo-desconocido")).to be_within(0.001).of(0.40)
  end

  it "por defecto: 60.000 tokens por conversación y 20 USD al mes; 0 = sin tope" do
    budget = described_class.new(tenant)
    expect([ budget.conversation_limit, budget.monthly_budget ]).to eq([ 60_000, 20.0 ])

    spend(25)
    expect(described_class.new(tenant).limit_reached(contact)).to eq("tope_mensual")
    tenant.ai_agent_config.update!(limits: { monthly_budget_usd: 0, conversation_tokens: 0 })
    expect(described_class.new(tenant).limit_reached(contact)).to be_nil
  end

  it "cuenta solo el mes actual y los tokens de la conversación en 24 h" do
    spend(30, at: 2.months.ago)
    AiAgentRun.create!(tenant: tenant, contact: contact, status: "replied", input_tokens: 50_000, output_tokens: 0,
                       created_at: 2.days.ago)
    budget = described_class.new(tenant)
    expect(budget.month_spend_usd).to be < 20
    expect(budget.limit_reached(contact)).to be_nil

    AiAgentRun.create!(tenant: tenant, contact: contact, status: "replied", input_tokens: 59_000, output_tokens: 1_000)
    expect(described_class.new(tenant).limit_reached(contact)).to eq("tope_conversacion")
  end

  it "avisa a los admin al 80 % y al 100 %, una sola vez por nivel en el mes" do
    admin
    spend(17)
    2.times { described_class.new(tenant).alert_if_needed! }
    expect(Notification.where(kind: "ai_agent_budget").pluck(:title)).to eq([ "El asistente IA usó el 80 % del presupuesto del mes" ])

    spend(4)
    described_class.new(tenant).alert_if_needed!
    expect(Notification.where(kind: "ai_agent_budget").last.body).to include("pasan a un asesor")
    expect(Notification.where(kind: "ai_agent_budget").count).to eq(2)
  end
end
