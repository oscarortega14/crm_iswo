# frozen_string_literal: true

require "rails_helper"

RSpec.describe WhatsappMessage, type: :model do
  let(:tenant)  { ActsAsTenant.current_tenant }
  let(:contact) { create(:contact, tenant: tenant) }
  subject { build(:whatsapp_message, :outbound, tenant: tenant, contact: contact) }

  describe "asociaciones" do
    it { is_expected.to belong_to(:tenant).optional }
    it { is_expected.to belong_to(:opportunity).optional }
    it { is_expected.to belong_to(:contact).optional }
  end

  describe "validaciones" do
    it { is_expected.to validate_presence_of(:from_number) }
    it { is_expected.to validate_presence_of(:to_number) }
    it "solo acepta valores de enum direction válidos" do
      WhatsappMessage::DIRECTIONS.each { |d| m = build(:whatsapp_message, :outbound, tenant: tenant, contact: contact, direction: d); expect(m.direction).to eq(d) }
    end

    it "solo acepta valores de enum provider válidos" do
      WhatsappMessage::PROVIDERS.each { |p| m = build(:whatsapp_message, :outbound, tenant: tenant, contact: contact, provider: p); expect(m.provider).to eq(p) }
    end

    it "solo acepta valores de enum status válidos" do
      WhatsappMessage::STATUSES.each { |s| m = build(:whatsapp_message, :outbound, tenant: tenant, contact: contact, status: s); expect(m.status).to eq(s) }
    end

    it "valida unicidad de provider_message_id por provider" do
      create(:whatsapp_message, :outbound, tenant: tenant, provider_message_id: "SM123")
      duplicate = build(:whatsapp_message, :outbound, tenant: tenant, provider_message_id: "SM123")
      expect(duplicate).not_to be_valid
      expect(duplicate.errors[:provider_message_id]).to be_present
    end

    it "permite mismo provider_message_id en providers distintos" do
      create(:whatsapp_message, :outbound, :cloud, tenant: tenant, provider_message_id: "abc123")
      other = build(:whatsapp_message, :outbound, :openwa, tenant: tenant, provider_message_id: "abc123")
      expect(other).to be_valid
    end

    it "permite provider_message_id nil en múltiples mensajes del mismo provider" do
      create(:whatsapp_message, :outbound, tenant: tenant, provider_message_id: nil)
      expect(build(:whatsapp_message, :outbound, tenant: tenant, provider_message_id: nil)).to be_valid
    end
  end

  describe "enums" do
    it "default status=pending" do
      expect(WhatsappMessage.new.status).to eq("pending")
    end

    it "expone predicates prefijados" do
      msg = build(:whatsapp_message, :outbound, tenant: tenant, status: "delivered")
      expect(msg.status_delivered?).to be(true)
      expect(msg.direction_out?).to be(true)
      expect(msg.provider_whatsapp_cloud?).to be(true)
    end
  end

  describe "scopes" do
    let!(:inbound)  { create(:whatsapp_message, :inbound, tenant: tenant, contact: contact) }
    let!(:outbound) { create(:whatsapp_message, :outbound, tenant: tenant, contact: contact) }

    it ".inbound filtra mensajes entrantes" do
      expect(WhatsappMessage.inbound).to include(inbound)
      expect(WhatsappMessage.inbound).not_to include(outbound)
    end

    it ".outbound filtra mensajes salientes" do
      expect(WhatsappMessage.outbound).to include(outbound)
      expect(WhatsappMessage.outbound).not_to include(inbound)
    end

    it ".recent ordena por created_at descendente" do
      expect(WhatsappMessage.recent.first.created_at).to be >= WhatsappMessage.recent.last.created_at
    end
  end

  describe "opt-in automático al recibir un mensaje entrante" do
    it "marca whatsapp_opt_in_at con source reply_stop_in si el contacto no tenía opt-in" do
      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact)

      expect(contact.reload.whatsapp_opted_in?).to be(true)
      expect(contact.whatsapp_opt_in_source).to eq("reply_stop_in")
    end

    it "no pisa un opt-in ya existente" do
      contact.mark_whatsapp_opt_in!(source: "manual")
      original_at = contact.whatsapp_opt_in_at

      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact)

      expect(contact.reload.whatsapp_opt_in_source).to eq("manual")
      expect(contact.whatsapp_opt_in_at).to eq(original_at)
    end

    it "no marca opt-in para mensajes salientes" do
      create(:whatsapp_message, :outbound, tenant: tenant, contact: contact)
      expect(contact.reload.whatsapp_opted_in?).to be(false)
    end

    it "no falla si el mensaje no tiene contacto asociado" do
      expect { create(:whatsapp_message, :inbound, tenant: tenant, contact: nil) }.not_to raise_error
    end
  end

  describe "opt-out al recibir una negativa" do
    def template_sent!
      create(:whatsapp_message, :outbound, tenant: tenant, contact: contact, automated: true, message_type: "template",
                                           template_name: "autorizacion", template_language: "es")
    end

    it "un «No» a la plantilla de una campaña es una baja" do
      template_sent!
      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "No")
      expect(contact.reload.whatsapp_opted_out?).to be(true)
    end

    it "un «No» en medio de una conversación responde a una pregunta: no es una baja" do
      template_sent!
      create(:whatsapp_message, :outbound, tenant: tenant, contact: contact, automated: true,
                                           body: "¿Ya tienes presupuesto para la certificación?")
      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "No")
      expect(contact.reload.whatsapp_opted_out?).to be(false)

      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Stop")
      expect(contact.reload.whatsapp_opted_out?).to be(true)
    end

    it "un «Sí» en plena conversación no es autorización ni le quita la baja a nadie" do
      contact.mark_whatsapp_opt_out!(source: "reply")
      template_sent!
      create(:whatsapp_message, :outbound, tenant: tenant, contact: contact, body: "¿Te envío la información?")
      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Sí")
      expect(contact.reload.whatsapp_opted_out?).to be(true)
      expect(contact.whatsapp_opt_in_source).not_to eq("reply_confirm")
    end

    it "«Cancelar» a un recordatorio de cita es sobre la cita, no una baja" do
      create(:appointment, tenant: tenant, contact: contact, starts_at: 1.day.from_now, ends_at: 1.day.from_now + 30.minutes,
                           client_reminders: { "24" => { "at" => Time.current.iso8601 } })
      template_sent!
      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Cancelar")
      expect(contact.reload.whatsapp_opted_out?).to be(false)
    end

    it "el botón \"No, autorizo\" registra opt-out y quita el opt-in" do
      contact.mark_whatsapp_opt_in!(source: "import")

      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "No, autorizo")

      contact.reload
      expect(contact.whatsapp_opted_out?).to be(true)
      expect(contact.whatsapp_opt_out_source).to eq("reply")
      expect(contact.whatsapp_opted_in?).to be(false)
    end

    it "un mensaje cualquiera posterior NO reactiva el opt-in de quien dijo que no" do
      contact.mark_whatsapp_opt_out!(source: "reply")

      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "hola, una pregunta")

      expect(contact.reload.whatsapp_opted_in?).to be(false)
      expect(contact.whatsapp_opted_out?).to be(true)
    end

    it "un \"Sí, autorizo\" explícito limpia el opt-out y marca opt-in" do
      contact.mark_whatsapp_opt_out!(source: "reply")

      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Sí, autorizo")

      contact.reload
      expect(contact.whatsapp_opted_in?).to be(true)
      expect(contact.whatsapp_opt_in_source).to eq("reply_confirm")
      expect(contact.whatsapp_opted_out?).to be(false)
    end

    it "un \"Sí\" de quien ya tenía opt-in por import lo marca como confirmado (reply_confirm)" do
      contact.mark_whatsapp_opt_in!(source: "import")

      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "Sí, autorizo")

      expect(contact.reload.whatsapp_opt_in_source).to eq("reply_confirm")
    end

    it "un \"Sí\" repetido no reescribe la fecha de la primera confirmación" do
      contact.mark_whatsapp_opt_in!(source: "reply_confirm")
      contact.update_columns(whatsapp_opt_in_at: 2.days.ago)
      original_at = contact.reload.whatsapp_opt_in_at

      create(:whatsapp_message, :inbound, tenant: tenant, contact: contact, body: "si")

      expect(contact.reload.whatsapp_opt_in_at).to eq(original_at)
    end
  end

  describe "auto-avance de etapa (StageAutomation)" do
    let(:opp) { create(:opportunity, :skip_bant_recalc, tenant: tenant, contact: contact) }

    it "entrante dispara whatsapp_inbound al crearse" do
      expect(Opportunities::StageAutomation).to receive(:call_for_contact)
        .with(contact: contact, opportunity: opp, trigger: "whatsapp_inbound")
      create(:whatsapp_message, :inbound, :cloud, tenant: tenant, contact: contact, opportunity: opp)
    end

    it "saliente dispara whatsapp_outbound solo cuando el proveedor confirma el envío" do
      msg = create(:whatsapp_message, :outbound, :cloud, tenant: tenant, contact: contact, opportunity: opp)

      expect(Opportunities::StageAutomation).to receive(:call_for_contact)
        .with(contact: contact, opportunity: opp, trigger: "whatsapp_outbound").once
      msg.update!(status: "sent")
      msg.update!(status: "delivered")
    end

    it "saliente fallido (p.ej. 131047) no dispara" do
      msg = create(:whatsapp_message, :outbound, :cloud, tenant: tenant, contact: contact, opportunity: opp)

      expect(Opportunities::StageAutomation).not_to receive(:call_for_contact)
      msg.update!(status: "failed", error_message: "131047")
    end

    it "ignora mensajes sin contacto (avisos de recordatorio al consultor)" do
      expect(Opportunities::StageAutomation).not_to receive(:call_for_contact)
      create(:whatsapp_message, :outbound, :cloud, :sent, tenant: tenant, contact: nil, opportunity: opp)
    end
  end
end
