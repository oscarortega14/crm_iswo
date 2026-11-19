# frozen_string_literal: true

# RFC-001 v2 del asistente §5 (etapa Calificada): «tras la demo pregunta qué le
# pareció». Marca cuándo se envió ese mensaje para no repetirlo.
class AddPostDemoFollowupToAppointments < ActiveRecord::Migration[8.1]
  def change
    add_column :appointments, :post_demo_followup_at, :datetime, comment: "mensaje «¿qué te pareció?» enviado"
  end
end
