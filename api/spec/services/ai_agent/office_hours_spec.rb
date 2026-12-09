# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgent::OfficeHours do
  let(:tenant) { ActsAsTenant.current_tenant }
  let(:zone) { ActiveSupport::TimeZone["America/Bogota"] }
  let(:hours) { described_class.new(tenant) }

  # Lunes a viernes de 8:00 a 15:00, como la agenda de ISWO.
  before do
    tenant.update!(timezone: "America/Bogota")
    tenant.ai_agent_config.update!(calendar: { work_days: [ 1, 2, 3, 4, 5 ], start_time: "08:00", end_time: "15:00" })
  end

  def at(text) = zone.parse(text)

  describe "#open?" do
    it "abre en horario y cierra fuera de él o el fin de semana" do
      expect(hours.open?(at("2026-12-07 08:00"))).to be(true)  # lunes
      expect(hours.open?(at("2026-12-07 14:59"))).to be(true)
      expect(hours.open?(at("2026-12-07 15:00"))).to be(false)
      expect(hours.open?(at("2026-12-07 07:59"))).to be(false)
      expect(hours.open?(at("2026-12-12 10:00"))).to be(false) # sábado
    end
  end

  describe "#business_time_between" do
    it "cuenta solo las horas de atención" do
      expect(hours.business_time_between(at("2026-12-07 09:00"), at("2026-12-07 11:00"))).to eq(2.hours)
      expect(hours.business_time_between(at("2026-12-07 14:00"), at("2026-12-08 09:00"))).to eq(2.hours)
    end

    it "salta la noche y el fin de semana: viernes 14:30 → lunes 9:30 son 2 h (30 min + 1,5 h)" do
      expect(hours.business_time_between(at("2026-12-11 14:30"), at("2026-12-14 09:30"))).to eq(2.hours)
    end

    it "un paso a asesor fuera de horario empieza a contar al abrir" do
      expect(hours.business_time_between(at("2026-12-07 20:00"), at("2026-12-08 10:00"))).to eq(2.hours)
    end
  end

  describe "#next_opening_phrase / #reply_when" do
    it "dice hoy, mañana o el día de la semana" do
      expect(hours.next_opening_phrase(at("2026-12-07 06:00"))).to eq("hoy desde las 8:00")
      expect(hours.next_opening_phrase(at("2026-12-07 18:00"))).to eq("mañana desde las 8:00")
      expect(hours.next_opening_phrase(at("2026-12-11 16:00"))).to eq("el lunes desde las 8:00")
    end

    it "en horario dice «pronto»" do
      expect(hours.reply_when(at("2026-12-07 10:00"))).to eq("pronto")
      expect(hours.reply_when(at("2026-12-12 10:00"))).to eq("el lunes desde las 8:00")
    end
  end
end
