# frozen_string_literal: true

# Por qué está en pausa el asistente en este chat. Solo las pausas «handoff»
# (el asistente lo pasó a un asesor) se reanudan solas si nadie responde en
# horario laboral (AiAgent::HandoffResume).
class AddWhatsappAutomationPauseReasonToContacts < ActiveRecord::Migration[8.1]
  def change
    add_column :contacts, :whatsapp_automation_pause_reason, :string,
               comment: "handoff (lo pasó el asistente) | human (escribió un asesor) | manual (botón Pausar)"
  end
end
