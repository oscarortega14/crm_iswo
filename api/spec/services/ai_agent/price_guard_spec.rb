# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgent::PriceGuard do
  def check(reply, approved: "", client: [])
    described_class.check(reply, approved: [ approved ], client_texts: client)
  end

  it "bloquea montos y porcentajes que no están en la información aprobada" do
    finding = check("Te ayudamos. El plan cuesta $1.500.000 al año. ¿Te interesa?",
                    approved: "Plan anual: 1.200.000 pesos.")
    expect(finding.values).to eq([ "$1.500.000" ])
    expect(finding.sentence).to eq("El plan cuesta $1.500.000 al año.")

    expect(check("Te damos un 15 % de descuento.").values).to eq([ "15 %" ])
    expect(check("Son 2 millones de pesos.").values).to eq([ "2 millones de pesos" ])
    expect(check("Cuesta USD 300 al mes.").values).to eq([ "USD 300" ])
  end

  it "acepta valores aprobados aunque estén escritos distinto" do
    approved = "Plan anual: 1,2 millones. Comisión de aliados: 20%."
    expect(check("El plan anual vale $1.200.000.", approved: approved)).to be_nil
    expect(check("Los aliados ganan el 20 por ciento.", approved: approved)).to be_nil
    expect(check("Son 1.200.000 pesos.", approved: approved)).to be_nil
  end

  it "acepta repetir lo que dijo el cliente (su presupuesto)" do
    expect(check("Con un presupuesto de $2.000.000 podemos revisar opciones.", client: [ "si 2.000.000" ])).to be_nil
  end

  it "no confunde horas, fechas, cantidades ni normas con precios" do
    text = "Tu demo es el viernes 11 a las 3 pm. Tenemos más de 100 módulos para ISO 9001 y 10 usuarios."
    expect(check(text)).to be_nil
  end
end
