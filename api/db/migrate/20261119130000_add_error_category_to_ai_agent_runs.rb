# frozen_string_literal: true

# RFC-001 v2 del asistente §17: cada error se clasifica por categoría y
# severidad al calificarlo (parcial o incorrecta).
class AddErrorCategoryToAiAgentRuns < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_agent_runs, :error_category, :string,
               comment: "AiAgentRun::ERROR_CATEGORIES (solo con calificación parcial o incorrecta)"
    add_column :ai_agent_runs, :error_severity, :string, comment: "critica | alta | media | baja"
  end
end
