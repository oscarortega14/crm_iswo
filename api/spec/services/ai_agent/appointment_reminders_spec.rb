# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiAgent::AppointmentReminders do
  let(:tenant)   { ActsAsTenant.current_tenant }
  let(:zone)     { ActiveSupport::TimeZone["America/Bogota"] }
  let(:owner)    { create(:user, :consultant, tenant: tenant) }
  let(:contact)  do
    create(:contact, tenant: tenant, first_name: "María", phone_e164: "+593991112233", email: "maria@example.com",
                     owner_user: owner)
  end
  let(:template) do
    create(:whatsapp_template, tenant: tenant, meta_template_name: "recordatorio_cita", meta_status: "APPROVED",
                               variable_labels: [ "Nombre", "Fecha y hora" ])
  end
  let!(:cloud_integration) do
    create(:ad_integration, :cloud, tenant: tenant, account_identifier: "+5731999999999",
                                    credentials: { "access_token" => "fake-access-token" })
  end
  let(:appointment) do
    create(:appointment, tenant: tenant, contact: contact, owner_user: owner, created_at: 3.days.ago,
                         starts_at: zone.parse("2026-10-06 10:00"), ends_at: zone.parse("2026-10-06 10:30"))
  end

  around do |example|
    old_provider = ENV.delete("WHATSAPP_PROVIDER")
    travel_to(ActiveSupport::TimeZone["America/Bogota"].parse("2026-10-05 10:30")) { example.run }
  ensure
    ENV["WHATSAPP_PROVIDER"] = old_provider if old_provider
  end

  before do
    allow(WhatsappDeliveryJob).to receive(:perform_later)
    tenant.update!(timezone: "America/Bogota")
    tenant.ai_agent_config.update!(reminders: { client_offsets: [ 24, 1 ], whatsapp_template_id: template.id })
  end

  it "24 h antes con la ventana cerrada: plantilla con nombre y fecha, y correo; una sola vez" do
    appointment
    expect { described_class.dispatch_due!(tenant) }.to have_enqueued_mail(AppointmentMailer, :reminder)
    msg = WhatsappMessage.direction_out.last
    expect(msg).to have_attributes(message_type: "template", template_name: "recordatorio_cita", automated: true,
                                   template_params: [ "María", "martes 6 de octubre, 10:00 a. m." ])
    expect(appointment.reload.client_reminders["24"]).to include("whatsapp_message_id" => msg.id, "email" => true)
    expect(appointment.client_reminders).not_to have_key("1")

    expect { described_class.dispatch_due!(tenant) }.not_to change(WhatsappMessage, :count)
  end

  it "con la ventana de 24 h abierta envía texto libre (sin plantilla) pidiendo confirmación" do
    create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "hola", created_at: 2.hours.ago)
    appointment
    described_class.dispatch_due!(tenant)
    msg = WhatsappMessage.direction_out.last
    expect(msg).to have_attributes(message_type: "text", automated: true)
    expect(msg.body).to include("María", "martes 6 de octubre, 10:00 a. m.", "CONFIRMO")
  end

  it "sin plantilla y con la ventana cerrada no envía WhatsApp (solo correo)" do
    tenant.ai_agent_config.update!(reminders: { whatsapp_template_id: nil })
    appointment
    expect { described_class.dispatch_due!(tenant) }.to have_enqueued_mail(AppointmentMailer, :reminder)
    expect(WhatsappMessage.direction_out.count).to eq(0)
  end

  it "omite el recordatorio de 24 h si la cita se agendó con menos anticipación" do
    appointment.update_columns(booked_at: 20.minutes.ago) # después de «24 h antes» (10:00 del día anterior)
    described_class.dispatch_due!(tenant)
    expect(appointment.reload.client_reminders["24"]).to eq("skipped" => "agendada con menos anticipación")
    expect(WhatsappMessage.direction_out.count).to eq(0)
  end

  it "sin WhatsApp ni correo no lo marca como enviado: queda omitido con el motivo y avisa al asesor" do
    tenant.ai_agent_config.update!(reminders: { whatsapp_template_id: nil })
    contact.update!(email: nil)
    appointment

    expect(described_class.dispatch_due!(tenant)).to eq(0)
    entry = appointment.reload.client_reminders["24"]
    expect(entry["skipped"]).to eq("no se pudo enviar: sin WhatsApp disponible (ventana de 24 h cerrada y sin " \
                                    "plantilla aprobada) y sin correo")
    expect(appointment.reminders_sent).to be_empty
    notification = Notification.find_by!(user: owner, kind: "appointment")
    expect(notification.title).to include("No se pudo enviar el recordatorio a María")
    # «Sí» o «Confirmo» no cuentan como respuesta a un recordatorio que no llegó
    expect(AiAgent::AppointmentReplies.pending_for(contact)).to be_nil

    expect { described_class.dispatch_due!(tenant) }.not_to change(Notification, :count)
  end

  it "si vencen varios a la vez solo envía el más cercano a la cita" do
    appointment
    travel_to(zone.parse("2026-10-06 09:20")) # el job estuvo detenido: vencieron el de 24 h y el de 1 h
    expect(described_class.dispatch_due!(tenant)).to eq(1)
    expect(WhatsappMessage.direction_out.count).to eq(1)
    expect(appointment.reload.client_reminders["24"]).to eq("skipped" => "llegó la hora del de 1 h")
    expect(appointment.client_reminders["1"]).to include("whatsapp_message_id")
  end

  it "una cita reprogramada para dentro de poco no recibe el recordatorio de 24 h (cuenta desde que se reprogramó)" do
    # Creada hace 3 días; a las 10:30 se reprograma para las 13:00 de hoy.
    appointment.update!(starts_at: zone.parse("2026-10-05 13:00"), ends_at: zone.parse("2026-10-05 13:30"),
                        booked_at: Time.current, client_reminders: {})
    described_class.dispatch_due!(tenant)
    expect(appointment.reload.client_reminders["24"]).to eq("skipped" => "agendada con menos anticipación")
    expect(WhatsappMessage.direction_out.count).to eq(0)

    travel_to(zone.parse("2026-10-05 12:05"))
    described_class.dispatch_due!(tenant)
    expect(appointment.reload.client_reminders["1"]).to include("whatsapp_message_id")
    expect(WhatsappMessage.direction_out.count).to eq(1)
  end

  it "no asistió: envía el mensaje para reagendar una vez" do
    appointment.update!(status: "no_show")
    service = described_class.new(tenant)
    expect { service.send_no_show_followup!(appointment) }.to have_enqueued_mail(AppointmentMailer, :no_show)
    expect(appointment.reload.no_show_followup_at).to be_present
    expect { service.send_no_show_followup!(appointment) }.not_to have_enqueued_mail(AppointmentMailer, :no_show)
  end

  describe "después de la demo: «¿qué te pareció?» (RFC §5)" do
    let(:done) do
      create(:appointment, tenant: tenant, contact: contact, owner_user: owner, status: "completed",
                           starts_at: 4.hours.ago, ends_at: 3.hours.ago)
    end

    it "con la ventana abierta envía texto libre una sola vez, pasadas las horas configuradas" do
      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Gracias", provider: "whatsapp_cloud")
      done
      expect(described_class.new(tenant).dispatch_post_demo!).to eq(1)
      msg = WhatsappMessage.direction_out.last
      expect(msg).to have_attributes(automated: true)
      expect(msg.body).to include("María", "¿Qué te pareció?")
      expect(done.reload.post_demo_followup_at).to be_present
      expect(described_class.new(tenant).dispatch_post_demo!).to eq(0)
    end

    it "antes de las horas configuradas, desactivado o con la ventana cerrada sin plantilla no envía nada" do
      create(:appointment, tenant: tenant, contact: contact, status: "completed", starts_at: 90.minutes.ago,
                           ends_at: 1.hour.ago)
      expect(described_class.new(tenant).dispatch_post_demo!).to eq(0)

      done
      expect(described_class.new(tenant).dispatch_post_demo!).to eq(0)
      expect(done.reload.post_demo_followup_at).to be_nil

      tenant.ai_agent_config.update!(reminders: { post_demo_followup: false })
      expect(described_class.new(tenant).dispatch_post_demo!).to eq(0)
    end

    it "con la ventana cerrada usa la plantilla elegida (nombre y empresa)" do
      tenant.ai_agent_config.update!(reminders: { post_demo_template_id: template.id })
      done
      expect(described_class.new(tenant).dispatch_post_demo!).to eq(1)
      expect(WhatsappMessage.direction_out.last).to have_attributes(message_type: "template",
                                                                    template_params: [ "María", tenant.name ])
    end
  end
end
