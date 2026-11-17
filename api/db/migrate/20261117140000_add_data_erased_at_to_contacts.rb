# frozen_string_literal: true

# Supresión de datos personales a pedido del titular (Ley 1581 de 2012;
# RFC-001 v2 del asistente §16). El contacto queda como constancia mínima
# (teléfono cifrado y baja de WhatsApp, para no volver a escribirle).
class AddDataErasedAtToContacts < ActiveRecord::Migration[8.1]
  def change
    add_column :contacts, :data_erased_at, :datetime,
               comment: "Se suprimieron sus datos personales (Ley 1581); solo queda el teléfono para respetar la baja"
  end
end
