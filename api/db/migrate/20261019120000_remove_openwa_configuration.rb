# frozen_string_literal: true

# OpenWA se quitó del CRM (WhatsApp sale solo por WhatsApp Cloud API).
# Borra su configuración: las integraciones OpenWA (URL, API key, Session ID)
# y las claves openwa_* / provider=openwa de tenants.settings["whatsapp"].
# Los mensajes históricos (whatsapp_messages.provider = "openwa") se
# conservan para que el historial de los chats siga visible.
class RemoveOpenwaConfiguration < ActiveRecord::Migration[8.1]
  def up
    execute "DELETE FROM ad_integrations WHERE provider = 'openwa'"

    execute <<~SQL
      UPDATE tenants
      SET settings = jsonb_set(
        settings, '{whatsapp}',
        (SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb)
           FROM jsonb_each(settings -> 'whatsapp')
          WHERE key NOT LIKE 'openwa%'
            AND NOT (key = 'provider' AND value = '"openwa"'::jsonb))
      )
      WHERE jsonb_typeof(settings -> 'whatsapp') = 'object'
        AND EXISTS (SELECT 1 FROM jsonb_each(settings -> 'whatsapp')
                     WHERE key LIKE 'openwa%' OR (key = 'provider' AND value = '"openwa"'::jsonb))
    SQL

    change_column_comment :ad_integrations, :provider, "meta | google | whatsapp_cloud"
    change_column_comment :whatsapp_messages, :provider, "whatsapp_cloud | openwa (solo historial)"
  end

  # La configuración borrada no se puede recuperar; solo se restauran los comentarios.
  def down
    change_column_comment :ad_integrations, :provider, "meta | google | whatsapp_cloud | openwa"
    change_column_comment :whatsapp_messages, :provider, "whatsapp_cloud | openwa"
  end
end
