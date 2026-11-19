# frozen_string_literal: true

module Api
  module V1
    # ========================================================================
    # AiAgentEvalCasesController — casos de regresión del asistente IA
    # ========================================================================
    # RFC-001 v2 del asistente §17: «todo error corregido se agrega como caso de
    # regresión en la suite antes de cerrarse». Se crean desde la cola «Por
    # revisar» con la conversación real anonimizada (§17: anonimizar PII antes
    # de usar conversaciones para ajustar prompts).
    #   GET    /api/v1/ai_agent/eval_cases                lista (admin/manager)
    #   GET    /api/v1/ai_agent/eval_cases/draft?run_id=  borrador desde una respuesta
    #   POST   /api/v1/ai_agent/eval_cases                { name, notes, consent, messages, expect, run_id }
    #   DELETE /api/v1/ai_agent/eval_cases/:id            (admin)
    # ========================================================================
    class AiAgentEvalCasesController < BaseController
      CONTEXT_MESSAGES = 8
      EMAIL = /[\w.+-]+@[\w-]+\.[\w.]+/
      PHONE = /\+?\d[\d\s().-]{6,}\d/
      TOOL_NAMES = (AiAgent::Tools::DEFINITIONS + [ AiAgent::Tools::CONSENT_DEFINITION ] +
                    AiAgent::Tools::CALENDAR_DEFINITIONS).map { |d| d.dig(:function, :name) }.freeze

      def index
        authorize :ai_agent, :evals?
        cases = current_tenant.ai_agent_eval_cases.recent.includes(:created_by)
        render json: { data: cases.map { |c| case_json(c) } }
      end

      # Conversación de esa respuesta hasta la pregunta del cliente, anonimizada.
      def draft
        authorize :ai_agent, :add_eval_case?
        run = current_tenant.ai_agent_runs.includes(:contact, :trigger_message).find(params[:run_id])
        render json: {
          data: { name: default_name(run), consent: run.contact&.data_consent_at.present?,
                  messages: context_messages(run), reply: run.reply_message&.body }
        }
      end

      def create
        authorize :ai_agent, :add_eval_case?
        attrs = params.require(:eval_case)
        @ai_agent_eval_case = current_tenant.ai_agent_eval_cases.new(
          name: attrs[:name].to_s.strip.parameterize(separator: "_").first(80),
          notes: attrs[:notes].to_s.strip.truncate(1000).presence,
          consent: ActiveModel::Type::Boolean.new.cast(attrs[:consent]) != false,
          messages: permitted_messages(attrs), expect: permitted_expect(attrs),
          created_by: current_user, source_run: current_tenant.ai_agent_runs.find_by(id: attrs[:run_id])
        )
        if @ai_agent_eval_case.save
          render json: { data: case_json(@ai_agent_eval_case) }, status: :created
        else
          render json: { error: "invalid", message: @ai_agent_eval_case.errors.full_messages.to_sentence },
                 status: :unprocessable_content
        end
      end

      def destroy
        authorize :ai_agent, :delete_eval_case?
        @ai_agent_eval_case = current_tenant.ai_agent_eval_cases.find(params[:id])
        @ai_agent_eval_case.destroy!
        head :no_content
      end

      private

      def permitted_messages(attrs)
        # Solo se leen dos valores de texto (quién habla y qué dice); no se asignan atributos.
        Array(attrs[:messages]).first(AiAgentEvalCase::MAX_MESSAGES + 1).map do |m|
          speaker = m[:role].to_s.presence_in(%w[user assistant]).to_s
          { "role" => speaker, "content" => m[:content].to_s.strip.truncate(2000) }
        end
      end

      def permitted_expect(attrs)
        raw = attrs[:expect]
        return {} unless raw.respond_to?(:permit)

        e = raw.permit(:status, includes_any: [], excludes: [], tools: [], no_tools: [])
        lists = %w[includes_any excludes tools no_tools].to_h do |k|
          [ k, Array(e[k]).map { |v| v.to_s.strip.truncate(200) }.compact_blank.first(10) ]
        end
        lists["tools"] &= TOOL_NAMES
        lists["no_tools"] &= TOOL_NAMES
        status = e[:status].presence_in(%w[replied handoff])
        lists.merge("status" => status).compact_blank
      end

      def context_messages(run)
        trigger = run.trigger_message
        return [] unless trigger

        names = [ run.contact&.first_name, run.contact&.last_name ].compact_blank.select { |n| n.length > 2 }
        run.contact.whatsapp_messages.where(created_at: ..trigger.created_at).where.not(body: [ nil, "" ])
           .order(created_at: :desc).limit(CONTEXT_MESSAGES).to_a.reverse.map do |m|
          { "role" => m.direction_in? ? "user" : "assistant", "content" => anonymize(m.body, names) }
        end
      end

      def anonymize(text, names)
        out = AiAgent::Safety.mask(text.to_s.truncate(2000)).text
        out = out.gsub(EMAIL, "cliente@ejemplo.com").gsub(PHONE, "3000000000")
        names.reduce(out) { |acc, n| acc.gsub(/\b#{Regexp.escape(n)}\b/i, "Cliente") }
      end

      def default_name(run)
        reason = run.review_reason || "caso"
        "regresion_#{reason}_#{run.created_at.strftime('%Y%m%d')}_#{run.id}"
      end

      def case_json(eval_case)
        {
          id: eval_case.id.to_s, name: eval_case.name, notes: eval_case.notes, consent: eval_case.consent,
          messages: eval_case.messages, expect: eval_case.expect, created_at: eval_case.created_at,
          created_by_name: eval_case.created_by&.name, source_run_id: eval_case.source_run_id&.to_s
        }
      end
    end
  end
end
