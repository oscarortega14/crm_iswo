# frozen_string_literal: true

# Trazabilidad del asistente IA (RFC-001 v2 del asistente §13 y §17):
# - ai_agent_config_versions: cada cambio de las instrucciones que guarda el
#   admin (Ajustes → Asistente IA) queda versionado, con quién, cuándo y motivo.
# - ai_agent_runs: con qué versión respondió, con qué versión del código
#   (huella de AiAgent::CODE_VERSION) y cuánto tardó.
class CreateAiAgentConfigVersions < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_agent_config_versions do |t|
      t.references :tenant, null: false, foreign_key: true, index: false
      t.references :user, foreign_key: { on_delete: :nullify }
      t.integer :number, null: false
      t.jsonb   :content, null: false, default: {}, comment: "Instrucciones vigentes (AiAgent::Config#version_content)"
      t.jsonb   :changed_fields, null: false, default: []
      t.string  :reason, limit: 300
      t.timestamps
    end
    add_index :ai_agent_config_versions, %i[tenant_id number], unique: true

    add_reference :ai_agent_runs, :config_version,
                  foreign_key: { to_table: :ai_agent_config_versions, on_delete: :nullify }
    add_column :ai_agent_runs, :code_version, :string, limit: 16
    add_column :ai_agent_runs, :latency_ms, :integer,
               comment: "Desde que llegó el mensaje del cliente hasta que se envió la respuesta"
    add_column :ai_agent_runs, :model_ms, :integer, comment: "Tiempo esperando a OpenAI"
  end
end
