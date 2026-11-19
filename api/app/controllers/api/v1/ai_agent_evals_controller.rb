# frozen_string_literal: true

module Api
  module V1
    # ========================================================================
    # AiAgentEvalsController — pruebas del asistente IA desde Ajustes
    # ========================================================================
    # RFC-001 v2 del asistente §13 y §14: las conversaciones de referencia
    # (AiAgent::Evaluation) contra el modelo real, sin entrar al servidor.
    #   GET  /api/v1/ai_agent/evals      últimas corridas (admin/manager)
    #   GET  /api/v1/ai_agent/evals/:id  resultado por caso (admin/manager)
    #   POST /api/v1/ai_agent/evals      { repeat: 1..3 } lanzar (admin)
    # Cuesta unos centavos de dólar de OpenAI por corrida; una a la vez.
    # ========================================================================
    class AiAgentEvalsController < BaseController
      def index
        authorize :ai_agent, :evals?
        runs = current_tenant.ai_agent_eval_runs.recent.includes(:user).limit(10)
        render json: {
          data: runs.map { |r| run_json(r) },
          meta: { cases: AiAgent::Evaluation.cases_for(current_tenant).size,
                  regression_cases: current_tenant.ai_agent_eval_cases.count }
        }
      end

      def show
        authorize :ai_agent, :evals?
        run = current_tenant.ai_agent_eval_runs.find(params[:id])
        render json: { data: run_json(run).merge(results: run.results) }
      end

      def create
        authorize :ai_agent, :run_evals?
        config = current_tenant.ai_agent_config
        return render_invalid("Falta la clave de OpenAI en el servidor.") unless AiAgent::OpenaiClient.configured?
        return render_invalid("Primero escribe la información del negocio.") if config.business_info.blank?

        if current_tenant.ai_agent_eval_runs.in_progress.exists?
          return render json: { error: "in_progress", message: "Ya hay una prueba en curso." }, status: :conflict
        end

        @ai_agent_eval = current_tenant.ai_agent_eval_runs.create!(user: current_user,
                                                                   repeat: params[:repeat].to_i.clamp(1, 3))
        AiAgentEvalJob.perform_later(@ai_agent_eval.id)
        render json: { data: run_json(@ai_agent_eval) }, status: :accepted
      end

      private

      def render_invalid(message)
        render json: { error: "invalid", message: message }, status: :unprocessable_content
      end

      def run_json(run)
        {
          id: run.id.to_s, status: run.status, repeat: run.repeat, total: run.total, passed: run.passed,
          failed: run.failed, model: run.model, config_version: run.config_version_number, error: run.error,
          user_name: run.user&.name, created_at: run.created_at, started_at: run.started_at,
          finished_at: run.finished_at
        }
      end
    end
  end
end
