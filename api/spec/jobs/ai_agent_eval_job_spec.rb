# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgentEvalJob do
  let(:tenant) { ActsAsTenant.current_tenant }
  let(:admin)  { create(:user, :admin, tenant: tenant) }
  let(:cases) do
    [
      { "name" => "saluda", "category" => "etapa", "consent" => true,
        "messages" => [ { "role" => "user", "content" => "Hola" } ], "expect" => { "includes_any" => [ "hola" ] } },
      { "name" => "sin_precio", "category" => "objecion", "consent" => true,
        "messages" => [ { "role" => "user", "content" => "¿Cuánto cuesta?" } ], "expect" => { "excludes" => [ "gratis" ] } }
    ]
  end

  around do |example|
    ENV["OPENAI_API_KEY"] = "sk-test"
    example.run
  ensure
    ENV.delete("OPENAI_API_KEY")
  end

  before do
    tenant.ai_agent_config.update!(business_info: "ISWO: software ISO 9001.")
    allow(AiAgent::Evaluation).to receive(:cases_for).and_return(cases)
  end

  it "corre los casos y guarda el resultado de cada uno con la versión de las instrucciones" do
    fake = FakeOpenaiClient.new({ content: "Hola, soy el asistente virtual." }, { content: "Es gratis" })
    allow(AiAgent::OpenaiClient).to receive(:new).and_return(fake)
    run = tenant.ai_agent_eval_runs.create!(user: admin)

    described_class.perform_now(run.id)

    run.reload
    expect(run).to have_attributes(status: "done", total: 2, passed: 1, model: "gpt-4.1-mini")
    expect(run.config_version_number).to be_present
    expect(run.results.map { |r| [ r["name"], r["passed"] ] }).to eq([ [ "saluda", true ], [ "sin_precio", false ] ])
    expect(run.results.last["failures"]).to include("dice «gratis»")
  end

  it "con repeat un caso pasa solo si pasa todas las veces" do
    fake = FakeOpenaiClient.new({ content: "Hola" }, { content: "Un asesor te confirma" },
                                { content: "Buenas" }, { content: "Un asesor te confirma" })
    allow(AiAgent::OpenaiClient).to receive(:new).and_return(fake)
    run = tenant.ai_agent_eval_runs.create!(user: admin, repeat: 2)

    described_class.perform_now(run.id)

    saluda = run.reload.results.find { |r| r["name"] == "saluda" }
    expect(saluda).to include("passed" => false, "attempts" => 2, "passed_attempts" => 1)
  end

  it "si algo falla la corrida queda con error y no se repite" do
    allow(AiAgent::Evaluation).to receive(:new).and_raise(RuntimeError, "boom")
    run = tenant.ai_agent_eval_runs.create!(user: admin)

    described_class.perform_now(run.id)
    expect(run.reload).to have_attributes(status: "error", error: "boom")
    expect { described_class.perform_now(run.id) }.not_to(change { run.reload.updated_at })
  end
end
