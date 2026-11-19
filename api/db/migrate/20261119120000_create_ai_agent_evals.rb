# frozen_string_literal: true

# Pruebas del asistente IA desde Ajustes (RFC-001 v2 del asistente §13, §14 y §17):
# - ai_agent_eval_runs: cada corrida de las conversaciones de referencia contra
#   el modelo real, con el resultado de cada caso.
# - ai_agent_eval_cases: casos de regresión creados desde la cola «Por revisar»
#   (un error corregido no debe reaparecer); se suman a config/ai_agent/eval_cases.yml.
class CreateAiAgentEvals < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_agent_eval_runs do |t|
      t.references :tenant, null: false, foreign_key: true, index: false
      t.references :user, foreign_key: { on_delete: :nullify }
      t.string   :status, null: false, default: "queued", comment: "queued | running | done | error"
      t.integer  :repeat, null: false, default: 1
      t.integer  :total, null: false, default: 0
      t.integer  :passed, null: false, default: 0
      t.jsonb    :results, null: false, default: [], comment: "[{name, category, passed, attempts, failures, reply, tools}]"
      t.string   :model
      t.integer  :config_version_number
      t.text     :error
      t.datetime :started_at
      t.datetime :finished_at
      t.timestamps
    end
    add_index :ai_agent_eval_runs, %i[tenant_id created_at]

    create_table :ai_agent_eval_cases do |t|
      t.references :tenant, null: false, foreign_key: true, index: false
      t.references :created_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.references :source_run, foreign_key: { to_table: :ai_agent_runs, on_delete: :nullify }
      t.string  :name, null: false, limit: 80
      t.text    :notes
      t.boolean :consent, null: false, default: true
      t.jsonb   :messages, null: false, default: [], comment: "[{role, content}] — contexto hasta la pregunta"
      t.jsonb   :expect, null: false, default: {}, comment: "Mismo formato que eval_cases.yml"
      t.timestamps
    end
    add_index :ai_agent_eval_cases, %i[tenant_id name], unique: true
  end
end
