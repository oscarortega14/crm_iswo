# frozen_string_literal: true

# Autorización de tratamiento de datos personales (Ley 1581 de 2012). El
# asistente IA la pide antes de guardar datos del cliente (RFC-001 v2 §13).
# Evidencia completa (texto del aviso y mensaje) en audit_events
# «contact.data_consent».
class AddDataConsentToContacts < ActiveRecord::Migration[8.1]
  def change
    add_column :contacts, :data_consent_at, :datetime,
               comment: "autorizó el tratamiento de datos personales (Ley 1581)"
    add_column :contacts, :data_consent_source, :string, comment: "ai_agent (asistente IA por WhatsApp)"
  end
end
