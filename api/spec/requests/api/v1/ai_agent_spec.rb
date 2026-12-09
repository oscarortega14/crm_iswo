# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::AiAgent", type: :request do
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

  it "admin guarda y activa; no deja activar sin información del negocio" do
    patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: { enabled: true } }.to_json
    expect(response).to have_http_status(:unprocessable_content)
    expect(json["message"]).to match(/información del negocio/)

    patch "/api/v1/ai_agent", headers: auth_headers(admin),
          params: { ai_agent: { enabled: true, assistant_name: "Sofía", business_info: "ISO 9001" } }.to_json
    expect(response).to have_http_status(:ok)
    expect(json["data"]).to include("enabled" => true, "active" => true, "assistant_name" => "Sofía",
                                    "model" => "gpt-4.1-mini", "openai_configured" => true)
  end

  it "admin guarda los números del piloto (normalizados) y los puede vaciar" do
    patch "/api/v1/ai_agent", headers: auth_headers(admin),
          params: { ai_agent: { pilot_numbers: [ "300 111 2222", "+573001112222", "+593991112233" ] } }.to_json
    expect(response).to have_http_status(:ok)
    expect(json.dig("data", "pilot_numbers")).to eq([ "+573001112222", "+593991112233" ])

    patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: { pilot_numbers: [ "abc" ] } }.to_json
    expect(response).to have_http_status(:unprocessable_content)

    patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: { pilot_numbers: [] } }.to_json
    expect(json.dig("data", "pilot_numbers")).to eq([])
  end

  it "manager consulta pero no cambia; consultor no accede" do
    get "/api/v1/ai_agent", headers: auth_headers(manager)
    expect(response).to have_http_status(:ok)
    patch "/api/v1/ai_agent", headers: auth_headers(manager), params: { ai_agent: { enabled: false } }.to_json
    expect(response).to have_http_status(:forbidden)
    get "/api/v1/ai_agent", headers: auth_headers(consultant)
    expect(response).to have_http_status(:forbidden)
  end

  it "PATCH /tenant no puede activar el asistente por la puerta de atrás" do
    patch "/api/v1/tenant", headers: auth_headers(admin),
          params: { tenant: { settings: { ai_agent: { enabled: true } } } }.to_json
    expect(tenant.reload.ai_agent_config.enabled?).to be(false)
  end

  it "probar el asistente devuelve la respuesta sin enviar nada" do
    tenant.ai_agent_config.update!(business_info: "ISO 9001")
    fake = FakeOpenaiClient.new({ content: "¡Hola! ¿En qué te ayudo?" })
    allow(AiAgent::OpenaiClient).to receive(:new).and_return(fake)

    post "/api/v1/ai_agent/test", headers: auth_headers(admin),
         params: { messages: [ { role: "user", content: "hola" } ], consent: true }.to_json
    expect(response).to have_http_status(:ok)
    expect(json.dig("data", "reply")).to eq("¡Hola! ¿En qué te ayudo?")
    expect(WhatsappMessage.count).to eq(0)
  end

  it "actividad: últimas respuestas y consumo de 30 días" do
    contact = create(:contact, tenant: tenant)
    AiAgentRun.create!(tenant: tenant, contact: contact, status: "replied", input_tokens: 900, output_tokens: 40)
    AiAgentRun.create!(tenant: tenant, contact: contact, status: "handoff", input_tokens: 100, output_tokens: 10)

    get "/api/v1/ai_agent/activity", headers: auth_headers(manager)
    expect(json["data"].size).to eq(2)
    expect(json.dig("meta", "last_30_days")).to include("replies" => 2, "handoffs" => 1, "input_tokens" => 1000)
  end

  it "métricas del piloto: conversaciones, leads por nivel, demos, transferencias, referidos, autorizaciones y bajas" do
    pipeline = create(:pipeline_with_stages, tenant: tenant)
    a = create(:contact, tenant: tenant, data_consent_at: 1.day.ago, data_consent_source: "ai_agent")
    b = create(:contact, tenant: tenant, whatsapp_opt_out_at: 2.days.ago, whatsapp_opt_out_source: "ai_agent")
    old = create(:contact, tenant: tenant, data_consent_at: 40.days.ago, data_consent_source: "ai_agent")
    AiAgentRun.create!(tenant: tenant, contact: a, status: "replied")
    AiAgentRun.create!(tenant: tenant, contact: a, status: "handoff", latency_ms: 9000, tool_calls: [
      { name: "pasar_a_asesor", arguments: { tipo: "compra_o_cotizacion", motivo: "Pide precio" }, result: "ok" }
    ])
    AiAgentRun.create!(tenant: tenant, contact: b, status: "replied", latency_ms: 11_000, tool_calls: [
      { name: "registrar_referido", arguments: {}, result: "Recomendación registrada: Ana. Un asesor lo contactará" },
      { name: "registrar_referido", arguments: {}, result: "Luis ya está en el CRM; un asesor le dará seguimiento." }
    ])
    AiAgentRun.create!(tenant: tenant, contact: old, status: "replied", created_at: 40.days.ago)
    hot = create(:opportunity, :skip_bant_recalc, tenant: tenant, contact: a, pipeline: pipeline,
                                                  pipeline_stage: pipeline.pipeline_stages.first, temperature: "hot")
    manual = create(:opportunity, :skip_bant_recalc, tenant: tenant, contact: b, pipeline: pipeline,
                                                     pipeline_stage: pipeline.pipeline_stages.first, temperature: "warm")
    hot.opportunity_logs.create!(tenant: tenant, action: "classify", changes_data: { source: "ai_agent", temperature: "hot" })
    manual.opportunity_logs.create!(tenant: tenant, action: "classify", changes_data: { source: "manual" })
    create(:appointment, tenant: tenant, contact: a, source: "ai_agent", status: "completed")
    create(:appointment, tenant: tenant, contact: b, source: "ai_agent")
    create(:appointment, tenant: tenant, contact: b, source: "user")

    get "/api/v1/ai_agent/activity", headers: auth_headers(manager)
    expect(json.dig("meta", "metrics")).to eq(
      "conversations" => 2, "leads" => { "cold" => 0, "warm" => 0, "hot" => 1 }, "demos" => 2,
      "demos_completed" => 1, "handoffs" => 1, "referrals" => 1, "consents" => 1, "opt_outs" => 1,
      "handoffs_by_type" => { "compra_o_cotizacion" => 1 },
      "response_time" => { "median_ms" => 10_000, "p90_ms" => 10_800, "samples" => 2 },
      "ratings" => { "correct" => 0, "partial" => 0, "incorrect" => 0 }, "review_pending" => 0,
      "injection_attempts" => 0, "sensitive_masked" => 0, "errors_by_category" => {}
    )
  end

  describe "mejora continua: calificación del asesor y cola de revisión (RFC §17)" do
    let(:own_contact)   { create(:contact, tenant: tenant, owner_user: consultant) }
    let(:other_contact) { create(:contact, tenant: tenant, owner_user: manager) }

    def run_for(contact, **attrs)
      question = create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "¿Tienen módulo de SST?")
      reply = create(:whatsapp_message, tenant: tenant, contact: contact, direction: "out", automated: true,
                                        body: "Un asesor te confirma ese detalle.")
      AiAgentRun.create!(tenant: tenant, contact: contact, status: "replied", trigger_message: question,
                         reply_message: reply, **attrs)
    end

    it "admin y consultor (en sus chats) califican; el consultor no califica chats ajenos; el visor no" do
      run = run_for(own_contact)
      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(consultant),
                                                    params: { rating: "incorrect", note: "No mencionó SST" }.to_json
      expect(response).to have_http_status(:ok)
      expect(run.reload).to have_attributes(rating: "incorrect", rating_note: "No mencionó SST", rated_by: consultant)

      post "/api/v1/ai_agent/runs/#{run_for(other_contact).id}/rating", headers: auth_headers(consultant),
                                                                       params: { rating: "correct" }.to_json
      expect(response).to have_http_status(:not_found)

      viewer = create(:user, :viewer, tenant: tenant)
      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(viewer), params: { rating: "correct" }.to_json
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(admin), params: { rating: "otra" }.to_json
      expect(response).to have_http_status(:unprocessable_content)

      # Quitar la calificación.
      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(admin), params: { rating: "" }.to_json
      expect(run.reload).to have_attributes(rating: nil, rating_note: nil, rated_by: nil)
    end

    it "categoría y severidad (§17): la severidad sugerida si no se elige; se borran al calificar correcta" do
      run = run_for(own_contact)
      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(admin),
                                                    params: { rating: "incorrect", category: "precio_fuera_de_base" }.to_json
      expect(json["data"]).to include("error_category" => "precio_fuera_de_base", "error_severity" => "critica")

      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(admin),
                                                    params: { rating: "partial", category: "tono_inadecuado", severity: "media" }.to_json
      expect(run.reload).to have_attributes(error_category: "tono_inadecuado", error_severity: "media")

      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(admin),
                                                    params: { rating: "partial", category: "inventada" }.to_json
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/ai_agent/runs/#{run.id}/rating", headers: auth_headers(admin),
                                                    params: { rating: "correct", category: "tono_inadecuado" }.to_json
      expect(run.reload).to have_attributes(error_category: nil, error_severity: nil)
    end

    it "métricas: errores por categoría con la ventana anterior (reincidencia), incluidos precios bloqueados" do
      run_for(own_contact, rating: "incorrect", error_category: "respuesta_incorrecta", error_severity: "critica")
      run_for(own_contact, rating: "incorrect", error_category: "respuesta_incorrecta", error_severity: "critica",
                           created_at: 40.days.ago)
      run_for(own_contact, status: "handoff", tool_calls: [ { name: "filtro_precios", automatic: true } ])

      get "/api/v1/ai_agent/activity", headers: auth_headers(manager)
      by_category = json.dig("meta", "metrics", "errors_by_category")
      expect(by_category["respuesta_incorrecta"]).to eq("current" => 1, "previous" => 1)
      expect(by_category["precio_fuera_de_base"]).to eq("current" => 1, "previous" => 0)
    end

    it "revisión semanal: tasas, etapas, objeciones y muestra (admin/manager)" do
      run_for(own_contact, status: "handoff")
      run_for(other_contact)
      create(:whatsapp_message, :inbound, tenant: tenant, contact: other_contact, body: "Me parece muy CARO")
      other_contact.update!(whatsapp_opt_out_at: Time.current)

      get "/api/v1/ai_agent/weekly_review", headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      data = json["data"]
      expect(data).to include("conversations" => 2, "handoff_rate" => 50.0, "opt_out_rate" => 50.0, "error_rate" => 0.0)
      expect(data["objections"].first).to include("key" => "caro", "conversations" => 1)
      expect(data["sample"].map { |c| c["contact_id"] }).to contain_exactly(own_contact.id.to_s, other_contact.id.to_s)
      expect(data["sample"].find { |c| c["contact_id"] == own_contact.id.to_s }).to include("handoff" => true)

      get "/api/v1/ai_agent/weekly_review", headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)
    end

    it "la bandeja recibe la respuesta del asistente con su calificación" do
      run = run_for(own_contact, rating: "partial")
      get "/api/v1/whatsapp_messages", headers: auth_headers(admin), params: { contact_id: own_contact.id }
      reply = json["data"].find { |m| m["id"] == run.reply_message_id.to_s }
      expect(reply.dig("attributes", "ai_run")).to include("id" => run.id.to_s, "rating" => "partial")
      question = json["data"].find { |m| m["id"] == run.trigger_message_id.to_s }
      expect(question.dig("attributes", "ai_run")).to be_nil
    end

    it "cola: preguntas sin información y respuestas mal calificadas; al revisarlas salen" do
      no_info = run_for(own_contact, status: "handoff", tool_calls: [
        { name: "pasar_a_asesor", arguments: { tipo: "sin_informacion", motivo: "Pregunta por SST" } }
      ])
      bad = run_for(other_contact, rating: "incorrect", rating_note: "Dato errado")
      run_for(other_contact, rating: "correct")

      get "/api/v1/ai_agent/review", headers: auth_headers(manager)
      expect(json["data"].map { |r| [ r["id"], r["reason"] ] }).to contain_exactly(
        [ no_info.id.to_s, "sin_informacion" ], [ bad.id.to_s, "incorrect" ]
      )
      expect(json["data"].find { |r| r["id"] == no_info.id.to_s }).to include(
        "question" => "¿Tienen módulo de SST?", "handoff_reason" => "Pregunta por SST"
      )

      post "/api/v1/ai_agent/runs/#{no_info.id}/review", headers: auth_headers(manager),
                                                        params: { note: "Agregado SST a la información" }.to_json
      expect(response).to have_http_status(:no_content)
      get "/api/v1/ai_agent/review", headers: auth_headers(manager)
      expect(json["data"].map { |r| r["id"] }).to eq([ bad.id.to_s ])

      get "/api/v1/ai_agent/review", headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/ai_agent/activity", headers: auth_headers(manager)
      expect(json.dig("meta", "metrics")).to include(
        "ratings" => { "correct" => 1, "partial" => 0, "incorrect" => 1 }, "review_pending" => 1
      )
    end
  end

  describe "base de conocimiento: responsable, fuente y validación (RFC §10)" do
    def save(attrs)
      patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: attrs }.to_json
    end

    it "sin validar al inicio; validar registra quién y cuándo; cambiar el texto borra la validación" do
      save(business_info: "ISO 9001")
      expect(json.dig("data", "knowledge", "sections", "business_info")).to include("validated_at" => nil, "stale" => true)

      save(knowledge: { owner_id: manager.id, sections: { business_info: { source: "Brochure 2026", validated: true } } })
      expect(response).to have_http_status(:ok)
      knowledge = json.dig("data", "knowledge")
      expect(knowledge).to include("owner_id" => manager.id.to_s, "owner_name" => manager.name, "review_days" => 90)
      expect(knowledge.dig("sections", "business_info")).to include("source" => "Brochure 2026",
                                                                    "validated_by_name" => admin.name, "stale" => false)
      expect(AiAgentConfigVersion.recent.first.content["knowledge"])
        .to include("Responsable: #{manager.name}", "fuente Brochure 2026; validada el")

      # Otro apartado cambia: la información del negocio sigue validada.
      save(faq: "¿Demo? Sin costo.")
      expect(json.dig("data", "knowledge", "sections", "business_info", "validated_at")).to be_present

      save(business_info: "ISO 9001 y 14001")
      expect(json.dig("data", "knowledge", "sections", "business_info")).to include("validated_at" => nil,
                                                                                    "source" => "Brochure 2026")
    end

    it "vence a los días de revisión; «revalidar» renueva la fecha" do
      save(business_info: "ISO 9001", knowledge: { review_days: 30, sections: { business_info: { validated: true } } })
      travel 31.days do
        get "/api/v1/ai_agent", headers: auth_headers(admin)
        expect(json.dig("data", "knowledge", "sections", "business_info", "stale")).to be(true)
        save(knowledge: { sections: { business_info: { validated: true, revalidate: true } } })
        expect(json.dig("data", "knowledge", "sections", "business_info", "stale")).to be(false)
      end
    end

    it "el responsable debe ser un usuario activo" do
      save(knowledge: { owner_id: SecureRandom.uuid })
      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "criterios de calificación (RFC §7)" do
    def save_criteria(attrs, user: admin)
      patch "/api/v1/ai_agent", headers: auth_headers(user), params: { ai_agent: { lead_criteria: attrs } }.to_json
    end

    it "trae los del RFC sin validar; validar registra quién y cuándo; cambiar un texto lo quita" do
      get "/api/v1/ai_agent", headers: auth_headers(manager)
      expect(json.dig("data", "lead_criteria", "hot")).to include("auditoría próxima")
      expect(json.dig("data", "lead_criteria", "validated_at")).to be_nil

      criteria = { cold: "Solo mira", warm: "Tiene norma", hot: "Auditoría en 3 meses", validated: true }
      save_criteria(criteria)
      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "lead_criteria")).to include("hot" => "Auditoría en 3 meses", "validated_by_name" => admin.name)
      validated_at = json.dig("data", "lead_criteria", "validated_at")

      travel 1.hour do
        save_criteria(criteria)
        expect(json.dig("data", "lead_criteria", "validated_at")).to eq(validated_at)
      end

      save_criteria(criteria.merge(hot: "Auditoría en 6 meses", validated: false))
      expect(json.dig("data", "lead_criteria", "validated_at")).to be_nil
      expect(AiAgentConfigVersion.recent.first.content["lead_criteria"]).to include("Caliente: Auditoría en 6 meses")
    end

    it "no deja un nivel vacío; manager no cambia" do
      save_criteria({ cold: "", warm: "x", hot: "y" })
      expect(response).to have_http_status(:unprocessable_content)
      save_criteria({ cold: "a", warm: "b", hot: "c" }, user: manager)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "objeciones aprobadas por dirección (RFC §6 y §18)" do
    def save_objections(list, user: admin, reason: nil)
      patch "/api/v1/ai_agent", headers: auth_headers(user),
            params: { ai_agent: { objections: list }, change_reason: reason }.to_json
    end

    it "sin guardar trae las cinco del RFC (texto de la validación comercial) sin aprobar" do
      get "/api/v1/ai_agent", headers: auth_headers(manager)
      objections = json.dig("data", "objections")
      expect(objections.map { |o| o["trigger"] }).to eq([ "Es caro", "Ya usamos Excel", "Ya tenemos otro software",
                                                         "No es el momento", "Lo tengo que consultar" ])
      expect(objections.pluck("approved_at")).to all(be_nil)
      expect(objections.first["validation_note"]).to include("Validación comercial del 19/11/2026")
    end

    it "aprobar registra quién y cuándo; editar el texto quita la aprobación; versión con motivo" do
      patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: { business_info: "ISO 9001" } }.to_json
      save_objections([ { key: "caro", trigger: "Es caro", response: "Incluye implementación.", approved: true } ],
                      reason: "Frank aprobó por correo")
      expect(response).to have_http_status(:ok)
      caro = json.dig("data", "objections").first
      expect(caro).to include("key" => "caro", "approved_by_name" => admin.name)
      expect(caro["approved_at"]).to be_present

      version = AiAgentConfigVersion.recent.first
      expect(version.changed_fields).to include("objections")
      expect(version.reason).to eq("Frank aprobó por correo")
      expect(version.content["objections"]).to include("«Es caro» → Incluye implementación.", admin.name)

      # Guardar igual conserva la aprobación original.
      travel 1.hour do
        save_objections([ { key: "caro", trigger: "Es caro", response: "Incluye implementación.", approved: true } ])
        expect(json.dig("data", "objections", 0, "approved_at")).to eq(caro["approved_at"])
      end

      save_objections([ { key: "caro", trigger: "Es caro", response: "Incluye todo.", approved: false } ])
      expect(json.dig("data", "objections", 0, "approved_at")).to be_nil
    end

    it "valida: texto obligatorio y largo máximo; manager no cambia" do
      save_objections([ { trigger: "Es caro", response: "" } ])
      expect(response).to have_http_status(:unprocessable_content)
      save_objections([ { trigger: "Es caro", response: "x" * 2_001 } ])
      expect(response).to have_http_status(:unprocessable_content)
      save_objections([ { trigger: "Es caro", response: "Vale la pena" } ], user: manager)
      expect(response).to have_http_status(:forbidden)
    end

    it "se pueden quitar todas" do
      save_objections([])
      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "objections")).to eq([])
    end
  end

  describe "trazabilidad: versiones de las instrucciones (RFC §13 y §17)" do
    it "cada cambio de instrucciones crea una versión con quién, cuándo, campos y motivo" do
      patch "/api/v1/ai_agent", headers: auth_headers(admin),
            params: { ai_agent: { business_info: "ISO 9001" }, change_reason: "Primera carga" }.to_json
      patch "/api/v1/ai_agent", headers: auth_headers(admin),
            params: { ai_agent: { business_info: "ISO 9001 y 14001", tone: "Formal" },
                      change_reason: "Agrega ISO 14001" }.to_json
      # Sin cambios en las instrucciones (solo encender): no hay versión nueva.
      patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: { enabled: true } }.to_json

      get "/api/v1/ai_agent/versions", headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(json["data"].map { |v| v["number"] }).to eq([ 2, 1 ])
      expect(json["data"].first).to include("user_name" => admin.name, "reason" => "Agrega ISO 14001",
                                            "changed_fields" => %w[business_info tone])

      get "/api/v1/ai_agent/versions/#{json['data'].first['id']}", headers: auth_headers(manager)
      expect(json.dig("data", "content")).to include("business_info" => "ISO 9001 y 14001", "tone" => "Formal",
                                                     "consent_required" => true)
      expect(AuditEvent.where(action: "ai_agent.update").last.metadata).to include("config_version" => 2)
    end

    it "topes de costo: se guardan validados y la actividad muestra el gasto del mes" do
      patch "/api/v1/ai_agent", headers: auth_headers(admin),
            params: { ai_agent: { limits: { conversation_tokens: "80000", monthly_budget_usd: "35.5",
                                            handoff_resume_hours: "4" } } }.to_json
      expect(json.dig("data", "limits")).to eq("conversation_tokens" => 80_000, "monthly_budget_usd" => 35.5,
                                               "per_minute" => 5, "spike_per_minute" => 30,
                                               "handoff_resume_hours" => 4)

      patch "/api/v1/ai_agent", headers: auth_headers(admin),
            params: { ai_agent: { limits: { monthly_budget_usd: "-1" } } }.to_json
      expect(response).to have_http_status(:unprocessable_content)

      get "/api/v1/ai_agent/activity", headers: auth_headers(manager)
      expect(json.dig("meta", "budget")).to include("month_usd" => 0.0, "monthly_budget_usd" => 35.5, "percent" => 0)
    end

    it "consultor no ve el historial" do
      get "/api/v1/ai_agent/versions", headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)
    end

    it "la actividad muestra versión, tiempos y tipo de paso a asesor" do
      contact = create(:contact, tenant: tenant)
      version = AiAgentConfigVersion.record!(tenant)
      AiAgentRun.create!(tenant: tenant, contact: contact, status: "handoff", config_version: version,
                         code_version: "abc123", latency_ms: 9500, model_ms: 1200,
                         tool_calls: [ { name: "pasar_a_asesor", arguments: { tipo: "inventado", motivo: "x" } } ])

      get "/api/v1/ai_agent/activity", headers: auth_headers(manager)
      expect(json["data"].first).to include("config_version" => 1, "code_version" => "abc123", "latency_ms" => 9500,
                                            "model_ms" => 1200, "handoff_type" => "otro")
    end
  end

  describe "activación y pausas en bloque" do
    let(:human)  { create(:contact, tenant: tenant) }
    let(:auto)   { create(:contact, tenant: tenant) }
    let(:quiet)  { create(:contact, tenant: tenant) }

    before do
      tenant.ai_agent_config.update!(business_info: "ISO 9001")
      create(:whatsapp_message, tenant: tenant, contact: human, direction: "in", body: "hola")
      create(:whatsapp_message, tenant: tenant, contact: auto, direction: "out", automated: true, body: "campaña")
      create(:whatsapp_message, tenant: tenant, contact: quiet, direction: "in", body: "info")
      # la respuesta del asesor pausa ese chat al crearse; se reanuda para simular chats de antes del asistente
      create(:whatsapp_message, tenant: tenant, contact: human, direction: "out", body: "Hola, soy Paula")
      human.update_columns(whatsapp_automation_paused_at: nil)
    end

    it "al encender con pause_human_chats pausa solo los chats que lleva un asesor" do
      patch "/api/v1/ai_agent", headers: auth_headers(admin),
            params: { ai_agent: { enabled: true }, pause_human_chats: true }.to_json
      expect(json.dig("meta", "paused_now")).to eq(1)
      expect(human.reload.whatsapp_automation_paused?).to be(true)
      expect([ auto, quiet ].map { |c| c.reload.whatsapp_automation_paused? }).to all(be(false))
      expect(json.dig("data", "paused_chats")).to eq(1)
    end

    it "pausar todos y reanudar todos (admin); manager no" do
      post "/api/v1/ai_agent/chats", headers: auth_headers(admin), params: { paused: true }.to_json
      expect(json.dig("meta", "changed")).to eq(3)
      expect(json.dig("data", "paused_chats")).to eq(3)

      post "/api/v1/ai_agent/chats", headers: auth_headers(admin), params: { paused: false }.to_json
      expect(json.dig("data", "paused_chats")).to eq(0)

      post "/api/v1/ai_agent/chats", headers: auth_headers(manager), params: { paused: true }.to_json
      expect(response).to have_http_status(:forbidden)
    end

    it "la bandeja informa si el asistente está respondiendo" do
      get "/api/v1/whatsapp_conversations", headers: auth_headers(consultant)
      expect(json.dig("meta", "assistant_active")).to be(false)

      tenant.ai_agent_config.update!(enabled: true)
      get "/api/v1/whatsapp_conversations", headers: auth_headers(consultant)
      expect(json.dig("meta", "assistant_active")).to be(true)
    end
  end

  describe "agenda" do
    let(:calendar) { FakeGoogleCalendar.new }

    before do
      allow(AiAgent::GoogleCalendar).to receive(:configured?).and_return(true)
      allow(AiAgent::GoogleCalendar).to receive(:service_account_email).and_return("crm@iswo.iam.gserviceaccount.com")
      allow(AiAgent::GoogleCalendar).to receive(:new).and_return(calendar)
    end

    it "admin guarda la agenda (validada) y la config expone el correo a compartir" do
      patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: { calendar: {
        calendar_id: "agenda@iswo.com.co", duration_minutes: 45, work_days: [ 1, 3, 5 ], start_time: "08:00",
        end_time: "17:00"
      } } }.to_json
      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "calendar")).to include("calendar_id" => "agenda@iswo.com.co", "duration_minutes" => 45,
                                                      "work_days" => [ 1, 3, 5 ])
      expect(json["data"]).to include("calendar_active" => true,
                                      "service_account_email" => "crm@iswo.iam.gserviceaccount.com")

      patch "/api/v1/ai_agent", headers: auth_headers(admin),
            params: { ai_agent: { calendar: { start_time: "18:00", end_time: "08:00" } } }.to_json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "probar conexión devuelve horarios libres; error de Google se muestra claro" do
      tenant.ai_agent_config.update!(calendar: { calendar_id: "agenda@iswo.com.co" })
      post "/api/v1/ai_agent/calendar_test", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "slots")).to be_present
      expect(json.dig("data", "can_write")).to be(true)
      # Crea un evento de prueba fuera de horario y lo borra al instante.
      expect(calendar.created.size).to eq(1)
      expect(calendar.created.first[:summary]).to eq("Prueba del CRM (se borra sola)")
      expect(calendar.deleted).to eq([ "evt_1" ])

      allow(calendar).to receive(:create_event).and_raise(AiAgent::GoogleCalendar::Error, "permiso de solo ver")
      post "/api/v1/ai_agent/calendar_test", headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(json["message"]).to match(/solo ver/)

      allow(calendar).to receive(:busy).and_raise(AiAgent::GoogleCalendar::Error, "No se encontró el calendario")
      post "/api/v1/ai_agent/calendar_test", headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(json["message"]).to match(/No se encontró/)
    end

    it "próximas citas y cancelar (manager); consultor no" do
      tenant.ai_agent_config.update!(calendar: { calendar_id: "agenda@iswo.com.co" })
      appointment = create(:appointment, tenant: tenant, google_event_id: "evt_9")

      get "/api/v1/ai_agent/appointments", headers: auth_headers(manager)
      expect(json["data"].map { |a| a["id"] }).to eq([ appointment.id.to_s ])

      post "/api/v1/ai_agent/appointments/#{appointment.id}/cancel", headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/ai_agent/appointments/#{appointment.id}/cancel", headers: auth_headers(manager)
      expect(response).to have_http_status(:no_content)
      expect(appointment.reload.status).to eq("canceled")
      expect(calendar.deleted).to eq([ "evt_9" ])
    end
  end

  describe "recordatorios y resultado de la cita" do
    let!(:template) { create(:whatsapp_template, tenant: tenant, variable_labels: %w[Nombre Fecha]) }

    it "guarda la configuración de recordatorios validada" do
      patch "/api/v1/ai_agent", headers: auth_headers(admin), params: { ai_agent: { reminders: {
        client_offsets: [ 1, 24, 7 ], whatsapp_template_id: template.id, email_enabled: false, staff_offset_minutes: 30
      } } }.to_json
      expect(json.dig("data", "reminders")).to include("client_offsets" => [ 24, 1 ], "email_enabled" => false,
                                                       "whatsapp_template_id" => template.id.to_s,
                                                       "staff_offset_minutes" => 30, "daily_summary" => true)

      patch "/api/v1/ai_agent", headers: auth_headers(admin),
            params: { ai_agent: { reminders: { whatsapp_template_id: 999_999 } } }.to_json
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "lista las citas pendientes de marcar y registra asistió / no asistió" do
      contact = create(:contact, tenant: tenant, email: "c@example.com", phone_e164: nil)
      past = create(:appointment, tenant: tenant, contact: contact, starts_at: 3.hours.ago, ends_at: 2.hours.ago)
      other = create(:appointment, tenant: tenant, contact: contact, starts_at: 5.hours.ago, ends_at: 4.hours.ago)

      get "/api/v1/ai_agent/appointments", headers: auth_headers(manager)
      expect(json.dig("meta", "awaiting_outcome").map { |a| a["id"] }).to contain_exactly(past.id.to_s, other.id.to_s)

      post "/api/v1/ai_agent/appointments/#{past.id}/outcome", headers: auth_headers(manager),
           params: { outcome: "attended" }.to_json
      expect(past.reload.status).to eq("completed")

      expect {
        post "/api/v1/ai_agent/appointments/#{other.id}/outcome", headers: auth_headers(manager),
             params: { outcome: "no_show" }.to_json
      }.to have_enqueued_mail(AppointmentMailer, :no_show)
      expect(other.reload).to have_attributes(status: "no_show")
      expect(json.dig("data", "no_show_followup_at")).to be_present
    end
  end
end
