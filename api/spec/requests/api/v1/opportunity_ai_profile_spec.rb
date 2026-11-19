# frozen_string_literal: true

require "rails_helper"

# RFC-001 v2 del asistente §11: campos del lead en la ficha de la oportunidad.
RSpec.describe "Api::V1::Opportunities ai_profile" do
  let(:tenant)   { ActsAsTenant.current_tenant }
  let(:admin)    { create(:user, :admin, tenant: tenant) }
  let(:pipeline) { create(:pipeline_with_stages, tenant: tenant) }
  let(:referrer) { create(:contact, tenant: tenant, first_name: "María", last_name: "Andrade") }
  let(:contact)  { create(:contact, tenant: tenant, referred_by_contact: referrer) }
  let(:opp) do
    create(:opportunity, :skip_bant_recalc, tenant: tenant, contact: contact, pipeline: pipeline,
                                            pipeline_stage: pipeline.pipeline_stages.first, expected_close_on: Date.new(2027, 1, 15))
  end

  it "el detalle trae resumen, intención, fecha de decisión, referidor y anuncio de origen; la lista no" do
    opp.opportunity_logs.create!(tenant: tenant, action: "classify", changes_data: {
      source: "ai_agent", temperature: "warm", resumen: "ISO 9001 para 40 personas", intencion: "Pedir cotización",
      decisor: "Gerente general"
    })
    create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Hola",
                                        raw_payload: { "referral" => { "source_id" => "120", "source_type" => "ad",
                                                                       "headline" => "Certifícate en ISO 9001" } })

    get "/api/v1/opportunities/#{opp.id}", headers: auth_headers(admin)
    profile = json.dig("data", "attributes", "ai_profile")
    expect(profile).to include("summary" => "ISO 9001 para 40 personas", "last_intent" => "Pedir cotización",
                               "decision_maker" => "Gerente general", "decision_date" => "2027-01-15",
                               "referrer" => { "id" => referrer.id.to_s, "name" => "María Andrade" })
    expect(profile["campaign"]).to include("name" => "Certifícate en ISO 9001", "ad_id" => "120")

    get "/api/v1/opportunities", headers: auth_headers(admin)
    expect(json["data"].first["attributes"]).not_to have_key("ai_profile")
  end

  it "sin calificación del asistente ni origen: campos vacíos" do
    other = create(:opportunity, :skip_bant_recalc, tenant: tenant, pipeline: pipeline,
                                                    pipeline_stage: pipeline.pipeline_stages.first)
    get "/api/v1/opportunities/#{other.id}", headers: auth_headers(admin)
    expect(json.dig("data", "attributes", "ai_profile")).to include("summary" => nil, "referrer" => nil, "campaign" => nil)
  end
end
