# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::KeyRotations — cuándo se rotó cada clave (RFC-001 v2 §16)
  # ==========================================================================
  # «Rotación de claves al menos una vez al año.» Las claves viven fuera del
  # CRM (variables del servidor o Ajustes → Integraciones), así que aquí solo
  # se registra la fecha en que el admin dice haberla rotado, quién lo hizo y
  # cuándo vence. Se avisa al responsable de seguridad desde los 11 meses.
  # Guardado en settings["ai_agent"]["key_rotations"] = { key => { on, by_id, by_name } }.
  # ==========================================================================
  class KeyRotations
    KEYS = {
      "openai" => "Clave de OpenAI (OPENAI_API_KEY)",
      "whatsapp_cloud" => "Token de WhatsApp Cloud (Meta)",
      "google_calendar" => "Cuenta de servicio de Google Calendar"
    }.freeze
    WARN_AFTER = 11.months
    MAX_AGE = 12.months
    NOTIFY_EVERY = 30.days

    def initialize(tenant)
      @tenant = tenant
      @config = tenant.ai_agent_config
    end

    def list
      saved = @config.raw["key_rotations"] || {}
      KEYS.map do |key, label|
        entry = saved[key] || {}
        on = entry["on"].presence && Date.iso8601(entry["on"])
        { key: key, label: label, configured: configured?(key), rotated_on: on, rotated_by_name: entry["by_name"],
          due_on: on && (on + MAX_AGE), status: status(on) }
      end
    end

    # on: fecha de la rotación (no futura ni de hace más de dos años).
    def record!(key, on:, user:)
      raise ArgumentError, "Clave desconocida." unless KEYS.key?(key)

      date = Date.iso8601(on.to_s)
      raise ArgumentError, "La fecha no puede ser futura ni de hace más de dos años." unless date.between?(2.years.ago.to_date, Date.current)

      saved = (@config.raw["key_rotations"] || {}).merge(key => { "on" => date.iso8601, "by_id" => user.id, "by_name" => user.name })
      @config.update_raw!("key_rotations" => saved)
      AuditLogger.record!(tenant: @tenant, user: user, action: "ai_agent.key_rotated", entity_type: "Tenant",
                          entity_id: @tenant.id, metadata: { key: key, rotated_on: date.iso8601 })
      date
    rescue Date::Error
      raise ArgumentError, "Fecha inválida."
    end

    # Claves con rotación vencida o por vencer: aviso en la campana (una vez cada 30 días por clave).
    def notify_due!
      list.select { |k| k[:configured] && %w[due_soon overdue].include?(k[:status]) }.count do |k|
        title = "Rotar #{k[:label]}"
        next false if Notification.where(tenant: @tenant, kind: "ai_agent_security", title: title,
                                         created_at: NOTIFY_EVERY.ago..).exists?

        body = k[:status] == "overdue" ? "Venció el #{I18n.l(k[:due_on])}: lleva más de un año sin rotar." : "Vence el #{I18n.l(k[:due_on])}."
        SecurityAlerts.new(@tenant).recipients.each do |user|
          Notification.create!(tenant: @tenant, user: user, kind: "ai_agent_security", title: title,
                               body: "#{body} Rótala y registra la fecha en Ajustes → Asistente IA.")
        end
        true
      end
    end

    private

    def status(on)
      return "unknown" unless on
      return "overdue" if on + MAX_AGE <= Date.current
      return "due_soon" if on + WARN_AFTER <= Date.current

      "ok"
    end

    def configured?(key)
      case key
      when "openai" then OpenaiClient.configured?
      when "google_calendar" then GoogleCalendar.configured?
      when "whatsapp_cloud" then @tenant.ad_integrations.provider_whatsapp_cloud.exists?
      end
    end
  end
end
