# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgent::HandoffResume do
  include ActiveJob::TestHelper

  let(:tenant) { ActsAsTenant.current_tenant }
  let(:zone) { ActiveSupport::TimeZone["America/Bogota"] }
  let(:owner) { create(:user, :consultant, tenant: tenant) }
  let(:contact) { create(:contact, tenant: tenant, owner_user: owner, phone_e164: "+573001112233") }

  around do |example|
    ENV["OPENAI_API_KEY"] = "sk-test"
    example.run
  ensure
    ENV.delete("OPENAI_API_KEY")
  end

  before do
    tenant.update!(timezone: "America/Bogota")
    tenant.ai_agent_config.update!(enabled: true, business_info: "ISWO: software ISO.",
                                   calendar: { work_days: [ 1, 2, 3, 4, 5 ], start_time: "08:00", end_time: "15:00" })
  end

  def at(text) = zone.parse(text)

  # El asistente pasó el chat a un asesor en ese momento.
  def hand_off_at(text)
    travel_to(at(text)) { contact.pause_whatsapp_automation!("handoff") }
  end

  def message(direction, text, created_at:, automated: false)
    travel_to(created_at) do
      create(:whatsapp_message, tenant: tenant, contact: contact, direction: direction, body: text,
                                automated: automated)
    end
  end

  it "retoma el chat tras 2 horas de atención sin respuesta del asesor y avisa" do
    hand_off_at("2026-12-07 09:00")

    count = travel_to(at("2026-12-07 11:05")) { described_class.call(tenant) }

    expect(count).to eq(1)
    expect(contact.reload.whatsapp_automation_paused?).to be(false)
    expect(contact.whatsapp_automation_pause_reason).to be_nil
    note = Notification.find_by(user: owner, kind: "ai_agent_handoff")
    expect(note.title).to eq("El asistente retomó el chat de #{contact.display_name}")
    expect(note.body).to include("2 horas de atención", "le responderá cuando escriba")
    expect(AuditEvent.where(action: "ai_agent.handoff_resumed", entity_id: contact.id)).to exist
  end

  it "no lo retoma antes de tiempo" do
    hand_off_at("2026-12-07 09:00")

    travel_to(at("2026-12-07 10:55")) { described_class.call(tenant) }

    expect(contact.reload.whatsapp_automation_paused?).to be(true)
  end

  it "cuenta solo horas de atención: viernes 14:30 se retoma el lunes 9:30, no a las 8:00" do
    hand_off_at("2026-12-11 14:30")

    travel_to(at("2026-12-14 08:00")) { described_class.call(tenant) }
    expect(contact.reload.whatsapp_automation_paused?).to be(true)

    travel_to(at("2026-12-14 09:31")) { described_class.call(tenant) }
    expect(contact.reload.whatsapp_automation_paused?).to be(false)
  end

  it "fuera del horario de atención no retoma nada" do
    hand_off_at("2026-12-11 09:00")

    travel_to(at("2026-12-12 10:00")) { described_class.call(tenant) } # sábado

    expect(contact.reload.whatsapp_automation_paused?).to be(true)
  end

  it "si el cliente escribió durante la pausa, el asistente le responde su último mensaje" do
    hand_off_at("2026-12-07 09:00")
    message("in", "¿Hola?", created_at: at("2026-12-07 09:30"))
    last = message("in", "¿Alguien me puede ayudar?", created_at: at("2026-12-07 10:00"))
    clear_enqueued_jobs

    travel_to(at("2026-12-07 11:05")) { described_class.call(tenant) }

    expect(WhatsappInboundAutomationJob).to have_been_enqueued.with(last.id).exactly(:once)
    expect(Notification.find_by(user: owner, kind: "ai_agent_handoff").body)
      .to include("le está respondiendo su último mensaje")
  end

  it "si el cliente no escribió, no le envía nada" do
    hand_off_at("2026-12-07 09:00")
    message("out", "Te va a responder una persona en breve.", created_at: at("2026-12-07 09:00"), automated: true)
    clear_enqueued_jobs

    travel_to(at("2026-12-07 11:05")) { described_class.call(tenant) }

    expect(contact.reload.whatsapp_automation_paused?).to be(false)
    expect(WhatsappInboundAutomationJob).not_to have_been_enqueued
  end

  it "si el asesor ya escribió en el chat, no lo retoma" do
    hand_off_at("2026-12-07 09:00")
    message("out", "Hola, soy Frank, te ayudo", created_at: at("2026-12-07 09:20"))

    expect(contact.reload.whatsapp_automation_pause_reason).to eq("human")
    travel_to(at("2026-12-07 11:05")) { described_class.call(tenant) }
    expect(contact.reload.whatsapp_automation_paused?).to be(true)
  end

  it "no toca las pausas manuales ni las de un asesor" do
    travel_to(at("2026-12-07 08:00")) { contact.pause_whatsapp_automation!("manual") }
    other = create(:contact, tenant: tenant, owner_user: owner, phone_e164: "+573004445566")
    travel_to(at("2026-12-07 08:00")) { other.pause_whatsapp_automation!("human") }

    travel_to(at("2026-12-07 14:00")) { described_class.call(tenant) }

    expect(contact.reload.whatsapp_automation_paused?).to be(true)
    expect(other.reload.whatsapp_automation_paused?).to be(true)
  end

  it "«Pausar todos» deja la pausa como manual" do
    hand_off_at("2026-12-07 09:00")
    create(:whatsapp_message, tenant: tenant, contact: contact, direction: "in", body: "hola")
    contact.resume_whatsapp_automation!
    tenant.ai_agent_config.set_paused!(tenant.ai_agent_config.chat_contacts, paused: true)

    expect(contact.reload.whatsapp_automation_pause_reason).to eq("manual")
  end

  it "con 0 horas no retoma nunca" do
    tenant.ai_agent_config.update!(limits: { handoff_resume_hours: 0 })
    hand_off_at("2026-12-07 08:00")

    travel_to(at("2026-12-07 14:00")) { described_class.call(tenant) }

    expect(contact.reload.whatsapp_automation_paused?).to be(true)
  end

  it "con el asistente apagado no retoma" do
    tenant.ai_agent_config.update!(enabled: false)
    hand_off_at("2026-12-07 08:00")

    travel_to(at("2026-12-07 14:00")) { described_class.call(tenant) }

    expect(contact.reload.whatsapp_automation_paused?).to be(true)
  end

  describe "configuración" do
    it "por defecto son 2 horas y se puede cambiar" do
      expect(tenant.ai_agent_config.limits["handoff_resume_hours"]).to eq(2)
      tenant.ai_agent_config.update!(limits: { handoff_resume_hours: "4" })
      expect(tenant.reload.ai_agent_config.limits["handoff_resume_hours"]).to eq(4)
    end

    it "rechaza valores que no son un número entero" do
      expect { tenant.ai_agent_config.update!(limits: { handoff_resume_hours: "dos" }) }
        .to raise_error(ArgumentError, /0 = nunca/)
    end
  end

  describe AiAgentHandoffResumeJob do
    it "recorre los tenants con chats pasados por el asistente" do
      hand_off_at("2026-12-07 09:00")

      travel_to(at("2026-12-07 11:05")) { described_class.perform_now }

      expect(contact.reload.whatsapp_automation_paused?).to be(false)
    end
  end
end
