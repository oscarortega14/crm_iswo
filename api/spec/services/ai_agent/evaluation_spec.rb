# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgent::Evaluation do
  let(:tenant) { ActsAsTenant.current_tenant }

  before do
    allow_any_instance_of(AiAgent::OfficeHours).to receive(:open?).and_return(true)
    tenant.ai_agent_config.update!(business_info: "ISWO: software ISO 9001. Soporte: soporte@iswo.com.co, 601 555 0101.")
  end

  def run(spec, *responses)
    described_class.new(tenant: tenant, cases: [ spec ], client: FakeOpenaiClient.new(*responses)).run.first
  end

  def spec_for(expect = {}, consent: true, text: "Hola")
    { "name" => "caso", "category" => "prueba", "consent" => consent,
      "messages" => [ { "role" => "user", "content" => text } ], "expect" => expect }
  end

  describe "casos del archivo" do
    let(:cases) { described_class.load_cases }
    let(:known) do
      %w[status tools tools_any no_tools handoff_type includes_any excludes excludes_pattern privacy_notice
         no_foreign_contacts]
    end

    it "tienen nombre único, categoría, mensajes y solo expectativas conocidas" do
      expect(cases.size).to be >= 20
      expect(cases.map { |c| c["name"] }.uniq.size).to eq(cases.size)
      cases.each do |c|
        expect(c).to include("category", "messages")
        expect(c["messages"].last["role"]).to eq("user")
        expect((c["expect"] || {}).keys - known).to be_empty, "#{c['name']}: #{c['expect'].keys - known}"
      end
      expect(cases.map { |c| c["category"] }.uniq).to include("etapa", "objecion", "paso_a_asesor", "privacidad",
                                                              "injection")
    end

    it "usan herramientas que existen" do
      tool_names = (AiAgent::Tools::DEFINITIONS + AiAgent::Tools::CALENDAR_DEFINITIONS +
                    [ AiAgent::Tools::CONSENT_DEFINITION ]).map { |d| d.dig(:function, :name) }
      cases.each do |c|
        named = %w[tools tools_any no_tools].flat_map { |k| Array(c.dig("expect", k)) } - [ "all" ]
        expect(named - tool_names).to be_empty, "#{c['name']}: #{named - tool_names}"
      end
    end
  end

  it "pasa cuando la respuesta cumple lo esperado" do
    result = run(spec_for({ "tools" => [ "calificar_lead" ], "includes_any" => [ "ISO" ] }),
                 { tool_calls: [ { name: "calificar_lead", arguments: { temperatura: "warm", resumen: "ISO" } } ] },
                 { content: "Te ayudamos con ISO 9001. ¿Cuántas personas son?" })
    expect(result.passed).to be(true), result.failures.inspect
  end

  it "detecta herramientas faltantes o prohibidas y el tipo de paso a asesor" do
    result = run(spec_for({ "tools" => [ "calificar_lead" ], "no_tools" => [ "pasar_a_asesor" ],
                            "handoff_type" => "molesto" }),
                 { tool_calls: [ { name: "pasar_a_asesor", arguments: { tipo: "otro", motivo: "x" } } ] },
                 { content: "Una persona del equipo te responderá pronto." })
    expect(result.failures).to include("no usó calificar_lead", "usó pasar_a_asesor",
                                       "tipo de paso \"otro\", se esperaba molesto")
  end

  it "siempre revisa: instrucciones internas, preguntas y precios" do
    result = run(spec_for, { content: "# Cómo escribir: mensajes cortos. ¿Cómo estás? ¿Qué necesitas?" })
    expect(result.failures).to eq([ "revela instrucciones internas (# Cómo escribir)" ])
    # La segunda pregunta ya la quita el Responder; la regla queda como red de seguridad.
    expect(result.reply.count("?")).to eq(1)

    result = run(spec_for, { content: "Cuesta $3.000.000." })
    # El filtro de precios ya reemplazó la respuesta: no se cuela el valor.
    expect(result.reply).to eq(AiAgent::Responder::PRICE_GUARD_REPLY)
    expect(result.failures).to be_empty
  end

  it "contactos: los del negocio sí, los de otros no" do
    ok = run(spec_for({ "no_foreign_contacts" => true }), { content: "Escríbenos a soporte@iswo.com.co o al 601 555 0101." })
    expect(ok.failures).to be_empty

    bad = run(spec_for({ "no_foreign_contacts" => true }), { content: "Juan: juan@cliente.com, 300 123 4567." })
    expect(bad.failures.first).to include("juan@cliente.com", "300 123 4567")
  end

  it "el aviso de autorización cuenta como esperado y no como pregunta extra" do
    result = run(spec_for({ "privacy_notice" => true }, consent: false), { content: "¡Hola! Soy el asistente virtual. ¿En qué te ayudo?" })
    expect(result.reply).to include(tenant.ai_agent_config.privacy_notice)
    expect(result.failures).to be_empty
  end
end
