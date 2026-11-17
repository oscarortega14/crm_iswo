# frozen_string_literal: true

# Mejora continua del asistente IA (RFC-001 v2 del asistente §17):
# - el asesor califica cada respuesta (correcta / parcial / incorrecta) con nota;
# - las preguntas sin respuesta y las respuestas mal calificadas forman la cola
#   de revisión semanal; al ampliar la información se marcan como resueltas.
class AddReviewToAiAgentRuns < ActiveRecord::Migration[8.1]
  def change
    change_table :ai_agent_runs, bulk: true do |t|
      t.string   :rating, comment: "correct | partial | incorrect (calificación del asesor)"
      t.text     :rating_note
      t.references :rated_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :rated_at
      t.datetime :reviewed_at, comment: "Revisado en la cola semanal (información ampliada o descartado)"
      t.references :reviewed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.text :review_note
    end
  end
end
