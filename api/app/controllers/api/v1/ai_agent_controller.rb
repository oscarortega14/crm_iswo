# frozen_string_literal: true

module Api
  module V1
    # ========================================================================
    # AiAgentController — Ajustes → Asistente IA (WhatsApp)
    # ========================================================================
    #   GET   /api/v1/ai_agent           configuración (admin/manager)
    #   PATCH /api/v1/ai_agent           guardar / activar (admin)
    #   POST  /api/v1/ai_agent/test      probar con una conversación simulada (admin)
    #   GET   /api/v1/ai_agent/activity  últimas respuestas, consumo y métricas del piloto (admin/manager)
    #   GET   /api/v1/ai_agent/versions      historial de cambios de las instrucciones (admin/manager)
    #   GET   /api/v1/ai_agent/versions/:id  contenido de una versión (admin/manager)
    #   GET   /api/v1/ai_agent/review               cola de revisión semanal (admin/manager)
    #   POST  /api/v1/ai_agent/runs/:id/rating      { rating, note } calificar una respuesta
    #                                               (admin/manager; consultor en sus chats)
    #   POST  /api/v1/ai_agent/runs/:id/review      { note } marcar revisada (admin/manager)
    #   GET   /api/v1/ai_agent/weekly_review        revisión semanal: tasas y muestra de 30 chats (admin/manager)
    #   GET   /api/v1/ai_agent/key_rotations        fecha de rotación de cada clave (admin/manager)
    #   POST  /api/v1/ai_agent/key_rotations        { key, rotated_on } registrar rotación (admin)
    #   POST  /api/v1/ai_agent/chats     pausar / reanudar el asistente en todos los chats (admin)
    #   POST  /api/v1/ai_agent/calendar_test            probar la agenda de Google: lee y crea/borra un evento (admin)
    #   GET   /api/v1/ai_agent/appointments             próximas citas (admin/manager)
    #   POST  /api/v1/ai_agent/appointments/:id/cancel  cancelar una cita (admin/manager)
    #   POST  /api/v1/ai_agent/appointments/:id/outcome { outcome: attended|no_show } (admin/manager)
    # ========================================================================
    class AiAgentController < BaseController
      def show
        authorize :ai_agent, :show?
        render json: { data: agent_config.as_json }
      end

      def update
        authorize :ai_agent, :update?
        attrs = params.require(:ai_agent).permit(
          :enabled, :default_owner_id, :consent_required, *AiAgent::Config::TEXT_FIELDS, { pilot_numbers: [] },
          :security_owner_id,
          { limits: %i[conversation_tokens monthly_budget_usd per_minute spike_per_minute handoff_resume_hours] },
          { objections: %i[key trigger response reframe validation_note approved] },
          { lead_criteria: %i[cold warm hot validated] },
          { knowledge: [ :owner_id, :review_days,
                         { sections: AiAgent::Config::KNOWLEDGE_SECTIONS.index_with { %i[source validated revalidate] } } ] },
          calendar: [ :calendar_id, :duration_minutes, :start_time, :end_time, :min_notice_hours, :max_days_ahead,
                      :location, { work_days: [] } ],
          reminders: [ :whatsapp_template_id, :no_show_template_id, :email_enabled, :staff_offset_minutes,
                       :daily_summary, :no_show_followup, :post_demo_followup, :post_demo_template_id,
                       :post_demo_hours, { client_offsets: [] } ]
        )
        was_enabled = agent_config.enabled?
        agent_config.update!(attrs, user: current_user)
        # Al encender: no meterse en conversaciones que un asesor ya lleva a mano.
        paused = 0
        if !was_enabled && current_tenant.reload.ai_agent_config.enabled? &&
           ActiveModel::Type::Boolean.new.cast(params[:pause_human_chats])
          config = current_tenant.ai_agent_config
          paused = config.set_paused!(config.human_chats, paused: true)
        end
        @agent_config = nil
        version = AiAgentConfigVersion.record!(current_tenant, user: current_user, reason: params[:change_reason])
        AuditLogger.record!(tenant: current_tenant, user: current_user, action: "ai_agent.update",
                            entity_type: "Tenant", entity_id: current_tenant.id,
                            metadata: { enabled: agent_config.enabled?, fields: attrs.keys, paused_chats: paused,
                                        config_version: version.number },
                            ip_address: request.remote_ip, user_agent: request.user_agent)
        render json: { data: current_tenant.reload.ai_agent_config.as_json, meta: { paused_now: paused } }
      rescue ArgumentError => e
        render json: { error: "invalid", message: e.message }, status: :unprocessable_content
      end

      # body: { paused: true|false } — «Pausar todos» / «Reanudar todos»
      def chats
        authorize :ai_agent, :update?
        paused = ActiveModel::Type::Boolean.new.cast(params.require(:paused))
        count = agent_config.set_paused!(agent_config.chat_contacts, paused: paused)
        AuditLogger.record!(tenant: current_tenant, user: current_user,
                            action: paused ? "ai_agent.pause_all" : "ai_agent.resume_all",
                            entity_type: "Tenant", entity_id: current_tenant.id, metadata: { chats: count },
                            ip_address: request.remote_ip, user_agent: request.user_agent)
        render json: { data: agent_config.as_json, meta: { changed: count } }
      end

      def versions
        authorize :ai_agent, :show?
        list = current_tenant.ai_agent_config_versions.recent.includes(:user).limit(100)
        render json: { data: list.map { |v| version_json(v) } }
      end

      def version
        authorize :ai_agent, :show?
        v = current_tenant.ai_agent_config_versions.find(params[:id])
        render json: { data: version_json(v).merge(content: v.content) }
      end

      # Calificación del asesor (RFC-001 v2 §17). rating vacío = quitarla.
      def rate_run
        authorize :ai_agent, :rate?
        run = current_tenant.ai_agent_runs.find(params[:id])
        raise ActiveRecord::RecordNotFound unless policy_scope(Contact).exists?(id: run.contact_id)

        rating = params[:rating].presence
        # Categoría y severidad (§17) solo cuando la respuesta estuvo mal; sin
        # severidad elegida, la sugerida para la categoría.
        wrong = %w[partial incorrect].include?(rating)
        category = (params[:category].presence if wrong)
        severity = (params[:severity].presence || AiAgentRun::ERROR_CATEGORIES[category] if category)
        run.update!(rating: rating, rating_note: (params[:note].to_s.strip.truncate(1000).presence if rating),
                    rated_by: (current_user if rating), rated_at: (Time.current if rating),
                    error_category: category, error_severity: severity)
        AuditLogger.record!(tenant: current_tenant, user: current_user, action: "ai_agent.rate",
                            entity_type: "AiAgentRun", entity_id: run.id,
                            metadata: { rating: rating, category: category, severity: severity },
                            ip_address: request.remote_ip, user_agent: request.user_agent)
        render json: { data: { id: run.id.to_s, rating: run.rating, rating_note: run.rating_note,
                               error_category: run.error_category, error_severity: run.error_severity } }
      rescue ActiveRecord::RecordInvalid
        render json: { error: "invalid", message: "Calificación inválida." }, status: :unprocessable_content
      end

      def review
        authorize :ai_agent, :review?
        runs = current_tenant.ai_agent_runs.review_queue.where(created_at: 90.days.ago..).recent
                             .includes(:contact, :trigger_message, :reply_message, :rated_by).limit(200)
        render json: { data: runs.map { |r| review_json(r) } }
      end

      # Revisada: se amplió la información del asistente o no hacía falta.
      def review_run
        authorize :ai_agent, :review?
        run = current_tenant.ai_agent_runs.find(params[:id])
        run.update!(reviewed_at: Time.current, reviewed_by: current_user,
                    review_note: params[:note].to_s.strip.truncate(1000).presence)
        AuditLogger.record!(tenant: current_tenant, user: current_user, action: "ai_agent.review",
                            entity_type: "AiAgentRun", entity_id: run.id,
                            ip_address: request.remote_ip, user_agent: request.user_agent)
        head :no_content
      end

      # Revisión semanal (§17): tasas de la semana y una muestra de conversaciones.
      def weekly_review
        authorize :ai_agent, :review?
        render json: { data: AiAgent::WeeklyReview.new(current_tenant).call }
      end

      def key_rotations
        authorize :ai_agent, :key_rotations?
        render json: { data: AiAgent::KeyRotations.new(current_tenant).list }
      end

      # body: { key, rotated_on: "AAAA-MM-DD" }
      def rotate_key
        authorize :ai_agent, :rotate_key?
        rotations = AiAgent::KeyRotations.new(current_tenant)
        rotations.record!(params.require(:key).to_s, on: params.require(:rotated_on), user: current_user)
        render json: { data: rotations.list }
      rescue ArgumentError => e
        render json: { error: "invalid", message: e.message }, status: :unprocessable_content
      end

      def calendar_test
        authorize :ai_agent, :test?
        scheduler = AiAgent::Scheduler.new(current_tenant)
        slots = scheduler.available_slots(limit: 5)
        scheduler.check_write_access!
        render json: { data: { ok: true, can_write: true,
                               slots: slots.map { |s| { starts_at: s.iso8601, label: scheduler.label(s) } } } }
      rescue AiAgent::GoogleCalendar::Error => e
        render json: { error: "calendar_error", message: e.message }, status: :unprocessable_content
      end

      def appointments
        authorize :ai_agent, :appointments?
        scheduler = AiAgent::Scheduler.new(current_tenant)
        upcoming = current_tenant.appointments.upcoming.includes(:contact, :owner_user).limit(50)
        pending  = current_tenant.appointments.awaiting_outcome.where(starts_at: 14.days.ago..)
                                 .includes(:contact, :owner_user).limit(50)
        render json: {
          data: upcoming.map { |a| appointment_json(a, scheduler) },
          meta: { awaiting_outcome: pending.map { |a| appointment_json(a, scheduler) } }
        }
      end

      def cancel_appointment
        authorize :ai_agent, :cancel_appointment?
        appointment = current_tenant.appointments.find(params[:id])
        AiAgent::Scheduler.new(current_tenant).cancel!(appointment)
        AuditLogger.record!(tenant: current_tenant, user: current_user, action: "appointment.cancel",
                            entity_type: "Appointment", entity_id: appointment.id,
                            ip_address: request.remote_ip, user_agent: request.user_agent)
        head :no_content
      rescue AiAgent::GoogleCalendar::Error => e
        render json: { error: "calendar_error", message: e.message }, status: :unprocessable_content
      end

      # Después de la cita: asistió (completed) o no asistió (no_show → mensaje para reagendar).
      def appointment_outcome
        authorize :ai_agent, :cancel_appointment?
        appointment = current_tenant.appointments.status_scheduled.find(params[:id])
        outcome = params.require(:outcome).to_s
        unless %w[attended no_show].include?(outcome)
          return render json: { error: "invalid", message: "Resultado inválido." }, status: :unprocessable_content
        end

        appointment.update!(status: outcome == "attended" ? "completed" : "no_show", outcome_at: Time.current)
        AiAgent::AppointmentReminders.new(current_tenant).send_no_show_followup!(appointment) if outcome == "no_show"
        AuditLogger.record!(tenant: current_tenant, user: current_user, action: "appointment.#{outcome}",
                            entity_type: "Appointment", entity_id: appointment.id,
                            ip_address: request.remote_ip, user_agent: request.user_agent)
        render json: { data: { status: appointment.status, no_show_followup_at: appointment.reload.no_show_followup_at } }
      end

      # body: { messages: [{ role: "user"|"assistant", content }], consent: bool }
      def test
        authorize :ai_agent, :test?
        unless AiAgent::OpenaiClient.configured?
          return render json: { error: "not_configured", message: "Falta configurar la clave de OpenAI en el servidor." },
                        status: :unprocessable_content
        end
        if agent_config.business_info.blank?
          return render json: { error: "invalid", message: "Escribe primero la información del negocio." },
                        status: :unprocessable_content
        end

        messages = Array(params[:messages]).map { |m| m.permit(:role, :content).to_h }
        consent = ActiveModel::Type::Boolean.new.cast(params[:consent]) == true
        result = AiAgent::Responder.preview(tenant: current_tenant, messages: messages, consent: consent)
        render json: { data: { reply: result.reply, status: result.status, tool_calls: result.tool_calls } }
      rescue AiAgent::OpenaiClient::Error => e
        render json: { error: "ai_error", message: e.message }, status: :bad_gateway
      end

      def activity
        authorize :ai_agent, :activity?
        runs = current_tenant.ai_agent_runs.recent.includes(:contact, :reply_message, :config_version).limit(50)
        since = 30.days.ago
        totals = current_tenant.ai_agent_runs.where(created_at: since..)
        render json: {
          data: runs.map { |r| run_json(r) },
          meta: {
            last_30_days: {
              replies:       totals.where(status: %w[replied handoff]).count,
              handoffs:      totals.where(status: "handoff").count,
              errors:        totals.where(status: "error").count,
              input_tokens:  totals.sum(:input_tokens),
              output_tokens: totals.sum(:output_tokens)
            },
            metrics: AiAgent::Metrics.new(current_tenant, since: since).call,
            budget: AiAgent::Budget.new(current_tenant).as_json
          }
        }
      end

      private

      def agent_config
        @agent_config ||= current_tenant.ai_agent_config
      end

      def appointment_json(appointment, scheduler)
        {
          id: appointment.id.to_s, starts_at: appointment.starts_at, ends_at: appointment.ends_at,
          label: scheduler.label(appointment.starts_at), contact_id: appointment.contact_id.to_s,
          contact_name: appointment.contact&.display_name, owner_name: appointment.owner_user&.name,
          notes: appointment.notes, source: appointment.source, confirmed_at: appointment.confirmed_at,
          reminders_sent: appointment.reminders_sent.keys.map(&:to_i).sort.reverse
        }
      end

      def run_json(run)
        {
          id: run.id.to_s, status: run.status, created_at: run.created_at,
          contact_id: run.contact_id.to_s, contact_name: run.contact&.display_name,
          reply: run.reply_message&.body, tool_calls: run.tool_calls, error: run.error,
          input_tokens: run.input_tokens, output_tokens: run.output_tokens,
          config_version: run.config_version&.number, code_version: run.code_version,
          latency_ms: run.latency_ms, model_ms: run.model_ms, handoff_type: run.handoff_type
        }
      end

      def review_json(run)
        {
          id: run.id.to_s, created_at: run.created_at, reason: run.review_reason,
          contact_id: run.contact_id.to_s, contact_name: run.contact&.display_name,
          question: run.trigger_message&.body, reply: run.reply_message&.body,
          rating: run.rating, rating_note: run.rating_note, rated_by_name: run.rated_by&.name,
          error_category: run.error_category, error_severity: run.error_severity,
          handoff_reason: run.tool_calls.reverse.find { |c| c["name"] == "pasar_a_asesor" }&.dig("arguments", "motivo")
        }
      end

      def version_json(version)
        {
          id: version.id.to_s, number: version.number, created_at: version.created_at,
          user_name: version.user&.name, reason: version.reason, changed_fields: version.changed_fields
        }
      end
    end
  end
end
