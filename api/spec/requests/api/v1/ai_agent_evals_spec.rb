# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::AiAgent pruebas y casos de regresión (RFC §13, §14 y §17)", type: :request do
  include ActiveJob::TestHelper

  let(:tenant)     { ActsAsTenant.current_tenant }
  let(:admin)      { create(:user, :admin, tenant: tenant) }
  let(:manager)    { create(:user, :manager, tenant: tenant) }
  let(:consultant) { create(:user, :consultant, tenant: tenant) }

  around do |example|
    ENV["OPENAI_API_KEY"] = "sk-test"
    example.run
  ensure
    ENV.delete("OPENAI_API_KEY")
  end

  before { tenant.ai_agent_config.update!(business_info: "ISWO: software ISO 9001.") }

  describe "correr pruebas" do
    it "admin lanza una corrida en segundo plano; no deja otra mientras corre" do
      expect do
        post "/api/v1/ai_agent/evals", headers: auth_headers(admin), params: { repeat: 2 }.to_json
      end.to have_enqueued_job(AiAgentEvalJob)
      expect(response).to have_http_status(:accepted)
      expect(json["data"]).to include("status" => "queued", "repeat" => 2, "user_name" => admin.name)

      post "/api/v1/ai_agent/evals", headers: auth_headers(admin)
      expect(response).to have_http_status(:conflict)

      get "/api/v1/ai_agent/evals", headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(json["data"].size).to eq(1)
      expect(json.dig("meta", "cases")).to eq(AiAgent::Evaluation.load_cases.size)
    end

    it "una corrida colgada más de 30 minutos no bloquea" do
      tenant.ai_agent_eval_runs.create!(user: admin, status: "running", created_at: 31.minutes.ago)
      post "/api/v1/ai_agent/evals", headers: auth_headers(admin)
      expect(response).to have_http_status(:accepted)
    end

    it "muestra el resultado por caso" do
      run = tenant.ai_agent_eval_runs.create!(user: admin, status: "done", total: 1, passed: 0,
                                              results: [ { name: "saluda", passed: false, failures: [ "x" ] } ])
      get "/api/v1/ai_agent/evals/#{run.id}", headers: auth_headers(manager)
      expect(json["data"]).to include("failed" => 1)
      expect(json.dig("data", "results", 0, "name")).to eq("saluda")
    end

    it "manager no lanza; consultor no ve; sin información del negocio no corre" do
      post "/api/v1/ai_agent/evals", headers: auth_headers(manager)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/ai_agent/evals", headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)

      tenant.ai_agent_config.update!(business_info: "")
      post "/api/v1/ai_agent/evals", headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "casos de regresión desde la cola" do
    let(:contact) do
      create(:contact, tenant: tenant, first_name: "Mariana", last_name: "Rojas", phone_e164: "+573001112233",
                       data_consent_at: 1.day.ago)
    end
    let!(:run) do
      create(:whatsapp_message, tenant: tenant, contact: contact, direction: "out", automated: true,
                                body: "Hola Mariana, ¿en qué te ayudo?", created_at: 3.minutes.ago)
      question = create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, created_at: 2.minutes.ago,
                                                     body: "Soy Mariana, mi correo es mariana@acme.co y mi cédula es 1020304050. ¿Cuánto cuesta?")
      reply = create(:whatsapp_message, tenant: tenant, contact: contact, direction: "out", automated: true,
                                        body: "Cuesta $1.000.000", created_at: 1.minute.ago)
      tenant.ai_agent_runs.create!(contact: contact, status: "replied", trigger_message: question,
                                   reply_message: reply, rating: "incorrect")
    end

    it "el borrador trae la conversación hasta la pregunta, anonimizada" do
      get "/api/v1/ai_agent/eval_cases/draft", headers: auth_headers(manager), params: { run_id: run.id }
      expect(response).to have_http_status(:ok)
      data = json["data"]
      expect(data["consent"]).to be(true)
      expect(data["messages"].map { |m| m["role"] }).to eq(%w[assistant user])
      last = data["messages"].last["content"]
      expect(last).to include("Soy Cliente", "cliente@ejemplo.com", "[documento oculto]")
      expect(last).not_to include("Mariana", "mariana@acme.co", "1020304050")
      expect(data["reply"]).to eq("Cuesta $1.000.000")
    end

    it "manager guarda el caso; queda en la suite como «regresion»; admin lo borra" do
      post "/api/v1/ai_agent/eval_cases", headers: auth_headers(manager), params: {
        eval_case: {
          name: "Precio inventado 19/11", run_id: run.id, consent: true, notes: "Dio un precio que no existe",
          messages: [ { role: "user", content: "¿Cuánto cuesta?" } ],
          expect: { status: "handoff", excludes: [ "$1.000.000", "" ], tools: [ "pasar_a_asesor", "inventada" ] }
        }
      }.to_json
      expect(response).to have_http_status(:created)
      expect(json["data"]).to include("name" => "precio_inventado_19_11", "created_by_name" => manager.name,
                                      "source_run_id" => run.id.to_s)
      expect(json.dig("data", "expect")).to eq("status" => "handoff", "excludes" => [ "$1.000.000" ],
                                               "tools" => [ "pasar_a_asesor" ])

      suite = AiAgent::Evaluation.cases_for(tenant)
      expect(suite.last).to include("name" => "precio_inventado_19_11", "category" => "regresion")

      id = json.dig("data", "id")
      delete "/api/v1/ai_agent/eval_cases/#{id}", headers: auth_headers(manager)
      expect(response).to have_http_status(:forbidden)
      delete "/api/v1/ai_agent/eval_cases/#{id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:no_content)
    end

    it "exige que termine con el cliente y que diga qué debe pasar" do
      post "/api/v1/ai_agent/eval_cases", headers: auth_headers(admin), params: {
        eval_case: { name: "x", messages: [ { role: "assistant", content: "Hola" } ], expect: { status: "replied" } }
      }.to_json
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/ai_agent/eval_cases", headers: auth_headers(admin), params: {
        eval_case: { name: "y", messages: [ { role: "user", content: "Hola" } ], expect: {} }
      }.to_json
      expect(response).to have_http_status(:unprocessable_content)
    end
  end
end
