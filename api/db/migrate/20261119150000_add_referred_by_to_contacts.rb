# frozen_string_literal: true

# RFC-001 v2 del asistente §11 (campo «referidor»): quién recomendó al contacto.
class AddReferredByToContacts < ActiveRecord::Migration[8.1]
  def change
    add_reference :contacts, :referred_by_contact, foreign_key: { to_table: :contacts, on_delete: :nullify },
                                                   comment: "contacto que lo recomendó (referido por el asistente)"
  end
end
