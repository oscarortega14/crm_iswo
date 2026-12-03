# frozen_string_literal: true

# Datos de los contactos absorbidos en una fusión que no cabían en el
# sobreviviente (otro correo, otro celular, otro documento…). Cifrado con
# Lockbox (`has_encrypted :merged_data, type: :json`) porque trae PII.
class AddMergedDataToContacts < ActiveRecord::Migration[8.1]
  def change
    add_column :contacts, :merged_data_ciphertext, :text,
               comment: "Lockbox: datos de contactos fusionados que no cabían en este [{contact_id, name, merged_at, fields, custom_fields}]"
  end
end
