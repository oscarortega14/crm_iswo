# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::Budget — topes de costo del asistente (RFC-001 v2 §13 y §16)
  # ==========================================================================
  # «Límite de tokens por conversación y alertas de consumo»; «rate limiting
  # por número para frenar costos descontrolados de API».
  #
  # Topes en Ajustes → Asistente IA (Config#limits; 0 = sin tope):
  #   conversation_tokens — tokens por contacto en 24 h (por defecto 60.000,
  #                         unos 40 mensajes). Al llegar, el chat pasa a un asesor.
  #   monthly_budget_usd  — gasto del mes calendario del tenant (por defecto
  #                         20 USD). Al 80 % avisa a los admin; al 100 % el
  #                         asistente pasa los chats a un asesor en vez de responder.
  # El costo se estima con los tokens de ai_agent_runs y el precio del modelo.
  # ==========================================================================
  class Budget
    ALERT_PERCENT = 80
    CONVERSATION_WINDOW = 24.hours
    # USD por millón de tokens (entrada, salida). Modelo desconocido: precio de la línea «mini».
    PRICES = {
      "gpt-4.1-mini" => [ 0.40, 1.60 ], "gpt-4.1" => [ 2.00, 8.00 ], "gpt-4.1-nano" => [ 0.10, 0.40 ],
      "gpt-4o-mini" => [ 0.15, 0.60 ], "gpt-4o" => [ 2.50, 10.00 ]
    }.freeze

    def self.usd(input_tokens, output_tokens, model = nil)
      input_price, output_price = PRICES.find { |name, _| model.to_s.start_with?(name) }&.last || PRICES["gpt-4.1-mini"]
      (input_tokens.to_i * input_price + output_tokens.to_i * output_price) / 1_000_000.0
    end

    def initialize(tenant)
      @tenant = tenant
      @limits = tenant.ai_agent_config.limits
    end

    def monthly_budget = @limits["monthly_budget_usd"].to_f
    def conversation_limit = @limits["conversation_tokens"].to_i

    def month_spend_usd
      @month_spend_usd ||= @tenant.ai_agent_runs.where(created_at: month_start..)
                                  .group(:model).pluck(:model, Arel.sql("SUM(input_tokens)"), Arel.sql("SUM(output_tokens)"))
                                  .sum { |model, input, output| self.class.usd(input, output, model) }
    end

    def month_percent
      return nil unless monthly_budget.positive?

      (month_spend_usd / monthly_budget * 100).round
    end

    def monthly_exceeded? = monthly_budget.positive? && month_spend_usd >= monthly_budget

    def conversation_tokens(contact)
      contact.ai_agent_runs.where(created_at: CONVERSATION_WINDOW.ago..).sum("input_tokens + output_tokens")
    end

    def conversation_exceeded?(contact)
      conversation_limit.positive? && conversation_tokens(contact) >= conversation_limit
    end

    # Tipo de paso a asesor si se llegó a un tope (Tools::HANDOFF_TYPES), o nil.
    def limit_reached(contact)
      return "tope_mensual" if monthly_exceeded?
      return "tope_conversacion" if conversation_exceeded?(contact)

      nil
    end

    # Avisa a los admin al cruzar el 80 % y el 100 % del mes; una vez por nivel y mes.
    def alert_if_needed!
      percent = month_percent
      return unless percent && percent >= ALERT_PERCENT

      level = percent >= 100 ? 100 : ALERT_PERCENT
      title = if level == 100
                "El asistente IA llegó al tope de costo del mes"
      else
                "El asistente IA usó el #{ALERT_PERCENT} % del presupuesto del mes"
      end
      return if Notification.where(tenant: @tenant, kind: "ai_agent_budget", title: title, created_at: month_start..).exists?

      body = "Gasto aproximado: USD #{format('%.2f', month_spend_usd)} de #{format('%.2f', monthly_budget)}." +
             (level == 100 ? " Los chats nuevos pasan a un asesor hasta el próximo mes o hasta subir el tope en Ajustes → Asistente IA." : "")
      @tenant.users.active.where(role: "admin").find_each do |user|
        Notification.create!(tenant: @tenant, user: user, kind: "ai_agent_budget", title: title, body: body)
      end
    end

    def as_json(*)
      { "month_usd" => month_spend_usd.round(4), "monthly_budget_usd" => monthly_budget, "percent" => month_percent,
        "conversation_tokens" => conversation_limit }
    end

    private

    def month_start
      Time.current.in_time_zone(@tenant.timezone.presence || "America/Bogota").beginning_of_month
    end
  end
end
