# frozen_string_literal: true

# ============================================================================
# AiAgentEvalJob — corre las conversaciones de referencia desde Ajustes
# ============================================================================
# RFC-001 v2 del asistente §13 y §14. Llama al modelo real con la configuración
# guardada (AiAgent::Evaluation, vía Responder.preview: no envía WhatsApp ni
# toca el CRM) y guarda el resultado de cada caso en AiAgentEvalRun. Con
# repeat > 1 un caso pasa solo si pasa todas las veces (el modelo varía).
# ============================================================================
class AiAgentEvalJob < ApplicationJob
  queue_as :default

  def perform(run_id)
    run = ActsAsTenant.without_tenant { AiAgentEvalRun.find_by(id: run_id) }
    return unless run&.status == "queued"

    ActsAsTenant.with_tenant(run.tenant) do
      run.update!(status: "running", started_at: Time.current, model: AiAgent::OpenaiClient.model_name,
                  config_version_number: AiAgentConfigVersion.record!(run.tenant).number)
      evaluation = AiAgent::Evaluation.new(tenant: run.tenant)
      attempts = Array.new(run.repeat) { evaluation.run }.flatten.group_by(&:name)
      results = attempts.map { |name, list| summarize(name, list) }
      run.update!(status: "done", finished_at: Time.current, results: results, total: results.size,
                  passed: results.count { |r| r[:passed] })
    end
  rescue StandardError => e
    run&.update_columns(status: "error", error: e.message.truncate(500), finished_at: Time.current, updated_at: Time.current)
    Rails.logger.warn("[AiAgentEvalJob] run=#{run_id} #{e.class}: #{e.message}")
  end

  private

  # Un resultado por caso; si falló, el primer intento fallido como ejemplo.
  def summarize(name, list)
    failed = list.reject(&:passed)
    sample = failed.first || list.first
    { name: name, category: sample.category, passed: failed.empty?, attempts: list.size,
      passed_attempts: list.size - failed.size, failures: sample.failures, reply: sample.reply.to_s.truncate(1000),
      tools: sample.tools, status: sample.status }
  end
end
