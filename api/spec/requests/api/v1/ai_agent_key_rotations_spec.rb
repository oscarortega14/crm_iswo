# frozen_string_literal: true

require "rails_helper"

# RFC-001 v2 del asistente §16: rotación de claves al menos una vez al año.
RSpec.describe "Api::V1::AiAgent key_rotations" do
  let(:tenant)  { ActsAsTenant.current_tenant }
  let(:admin)   { create(:user, :admin, tenant: tenant, name: "Ana Admin") }
  let(:manager) { create(:user, :manager, tenant: tenant) }

  around do |example|
    ENV["OPENAI_API_KEY"] = "sk-test"
    example.run
  ensure
    ENV.delete("OPENAI_API_KEY")
  end

  it "admin registra la fecha; queda quién, cuándo vence y el evento en Auditoría; manager solo consulta" do
    post "/api/v1/ai_agent/key_rotations", headers: auth_headers(admin),
                                           params: { key: "openai", rotated_on: "2026-11-01" }.to_json
    expect(response).to have_http_status(:ok)
    openai = json["data"].find { |k| k["key"] == "openai" }
    expect(openai).to include("configured" => true, "rotated_on" => "2026-11-01", "rotated_by_name" => "Ana Admin",
                              "due_on" => "2027-11-01", "status" => "ok")
    expect(AuditEvent.find_by(action: "ai_agent.key_rotated").metadata).to include("key" => "openai")
    expect(tenant.reload.ai_agent_config.raw["key_rotations"]).to have_key("openai")
    expect(AiAgentConfigVersion.where(tenant: tenant)).to be_empty

    get "/api/v1/ai_agent/key_rotations", headers: auth_headers(manager)
    expect(json["data"].map { |k| k["key"] }).to eq(%w[openai whatsapp_cloud google_calendar])
    post "/api/v1/ai_agent/key_rotations", headers: auth_headers(manager),
                                           params: { key: "openai", rotated_on: "2026-11-01" }.to_json
    expect(response).to have_http_status(:forbidden)
  end

  it "rechaza claves desconocidas y fechas futuras o inválidas" do
    [ { key: "otra", rotated_on: "2026-11-01" }, { key: "openai", rotated_on: 1.day.from_now.to_date.iso8601 },
      { key: "openai", rotated_on: "ayer" } ].each do |body|
      post "/api/v1/ai_agent/key_rotations", headers: auth_headers(admin), params: body.to_json
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  it "a los 11 meses avisa al responsable de seguridad una vez; al año queda vencida" do
    admin
    rotations = AiAgent::KeyRotations.new(tenant)
    rotations.record!("openai", on: 11.months.ago.to_date.iso8601, user: admin)
    expect(rotations.list.first[:status]).to eq("due_soon")

    expect { KeyRotationReminderJob.perform_now }.to change { Notification.where(kind: "ai_agent_security").count }.by(1)
    expect { KeyRotationReminderJob.perform_now }.not_to(change { Notification.count })

    rotations.record!("openai", on: 13.months.ago.to_date.iso8601, user: admin)
    expect(rotations.list.first[:status]).to eq("overdue")
  end
end
