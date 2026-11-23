# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgent::ClaimGuard do
  def check(reply, approved: "")
    described_class.check(reply, approved: [ approved ])
  end

  it "bloquea las frases absolutas que dirección no aprobó (validación del 19/11/2026)" do
    finding = check("Hola. Con nosotros el resultado está garantizado. ¿Agendamos?")
    expect(finding.phrases).to eq([ "garantizado" ])
    expect(finding.sentence).to eq("Con nosotros el resultado está garantizado.")

    expect(check("Cumplimos al 100 % de los clientes.").phrases).to eq([ "100 %" ])
    expect(check("Funciona cien por ciento.").phrases).to eq([ "100 %" ])
    expect(check("No tenemos letra menuda: es sin costos ocultos.").phrases).to eq([ "sin costos ocultos" ])
    expect(check("Tienes usuarios ilimitados.").phrases).to eq([ "ilimitado" ])
    expect(check("Verás el retorno de inversión en meses.").phrases).to eq([ "retorno de inversión" ])
    expect(check("Te damos soporte en tiempo real.").phrases).to eq([ "soporte en tiempo real" ])
  end

  it "prometer la certificación nunca pasa, aunque la información aprobada lo diga" do
    approved = "Te aseguramos la certificación."
    expect(check("Con SIG ISWO obtendrás la certificación ISO 9001.", approved: approved).phrases)
      .to eq([ "certificación asegurada" ])
    expect(check("Te aseguramos la certificación.", approved: approved).phrases).to include("certificación asegurada")
  end

  it "acepta lo que está en la información aprobada, salvo «ilimitado» junto a almacenamiento" do
    approved = "Se contemplan usuarios y sedes ilimitados, según el alcance contratado."
    expect(check("Incluye usuarios y sedes ilimitados según el alcance contratado.", approved: approved)).to be_nil
    expect(check("El almacenamiento también es ilimitado.", approved: approved).phrases)
      .to eq([ "almacenamiento ilimitado" ])
  end

  it "deja pasar las negaciones y el lenguaje aprobado sin absolutos" do
    expect(check("No garantizamos la certificación: la decide el organismo certificador.")).to be_nil
    expect(check("La certificación no está garantizada; SIG ISWO facilita las evidencias.")).to be_nil
    expect(check("SIG ISWO ofrece más de 100 flujos de trabajo ISO automatizados.")).to be_nil
    expect(check("Contamos con soporte profesional humano por WhatsApp y videollamada.")).to be_nil
  end

  it "las objeciones por defecto (texto aprobado) pasan el filtro" do
    AiAgent::Config::DEFAULT_OBJECTIONS.each do |objection|
      expect(check("#{objection['response']} #{objection['reframe']}")).to be_nil, objection["key"]
    end
  end
end
