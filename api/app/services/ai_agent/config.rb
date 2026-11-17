# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::Config — configuración del asistente IA de WhatsApp por tenant
  # ==========================================================================
  # Vive en tenant.settings["ai_agent"] y la edita el admin en
  # Ajustes → Asistente IA:
  #   enabled          — responde automáticamente por WhatsApp
  #   assistant_name   — cómo se presenta («Sofía, asistente de ISWO»)
  #   business_info    — servicios, precios, proceso, horarios, ubicación…
  #   faq              — preguntas frecuentes con su respuesta
  #   tone             — cómo debe escribir
  #   sales_process    — proceso comercial: siguiente paso por etapa,
  #                      objeciones y trato a clientes (hasta comprar y recomendar)
  #   qualification    — qué debe averiguar para calificar al lead
  #   handoff_rules    — cuándo pasarle la conversación a una persona
  #   privacy_notice   — aviso de autorización de datos (Ley 1581) que el
  #                      asistente pide antes de guardar datos del cliente
  #   consent_required — pedir esa autorización (por defecto sí)
  #   pilot_numbers    — piloto: si hay números (E.164), solo les responde a
  #                      ellos; vacío = responde a todos
  #   limits           — topes de costo (AiAgent::Budget): conversation_tokens
  #                      (por contacto en 24 h) y monthly_budget_usd; 0 = sin tope
  #
  # Agenda (fase 2, AiAgent::Scheduler) en settings["ai_agent"]["calendar"]:
  #   calendar_id, duration_minutes, work_days (0=domingo…6), start_time,
  #   end_time, min_notice_hours, max_days_ahead, location
  #
  # Recordatorios (fase 3, AiAgent::AppointmentReminders) en ["reminders"]:
  #   client_offsets (horas antes), whatsapp_template_id, no_show_template_id,
  #   email_enabled, staff_offset_minutes, daily_summary, no_show_followup
  # ==========================================================================
  class Config
    TEXT_FIELDS = %w[assistant_name business_info faq tone sales_process qualification handoff_rules
                     privacy_notice].freeze
    MAX_LENGTH  = 12_000

    DEFAULTS = {
      "tone"          => "Cercano y profesional, en español, con frases cortas como en WhatsApp. " \
                         "Máximo un emoji por mensaje.",
      "sales_process" => <<~TEXT.strip,
        Etapas y siguiente paso que propones:
        - Cliente nuevo o en primer contacto: entiende qué necesita, resuelve sus dudas y califícalo. Siguiente paso: una reunión o demostración con un asesor.
        - Calificado (ya sabemos qué necesita): agenda la reunión o demostración y confirma que asistirá. Después de la reunión, pregúntale qué le pareció. Siguiente paso: la propuesta.
        - Con propuesta: haz seguimiento, resuelve sus objeciones y averigua quién decide y para cuándo. Siguiente paso: cerrar; cuando quiera comprar, pásalo a un asesor para el contrato y el pago.
        - Cliente (ya compró): agradécele, resuelve o dirige sus solicitudes al canal de soporte y, si está satisfecho, pídele que te recomiende a alguien que pueda necesitar lo mismo.
        - Si no le interesa: respeta su decisión y deja la puerta abierta.
        Objeciones frecuentes: si dice que es caro, muestra el valor y lo que incluye; si dice que no es el momento, pregunta qué tendría que pasar para retomarlo; si lo tiene que consultar, ofrece información para compartir con quien decide.
      TEXT
      "qualification" => "Qué necesita, para cuándo lo necesita, tamaño de la empresa, si ya tiene " \
                         "presupuesto y si es quien toma la decisión.",
      "handoff_rules" => "Pasa la conversación a un asesor si el cliente lo pide, si está molesto, si " \
                         "pide una cotización formal o un descuento, o si pregunta algo que no está en " \
                         "la información del negocio.",
      "privacy_notice" => "Para ayudarte y hacerte seguimiento guardaremos los datos que nos compartas (nombre, " \
                          "empresa, correo y esta conversación), según nuestra política de tratamiento de datos " \
                          "personales. ¿Nos autorizas?"
    }.freeze

    CALENDAR_DEFAULTS = {
      "calendar_id" => "", "duration_minutes" => 30, "work_days" => [ 1, 2, 3, 4, 5 ],
      "start_time" => "08:00", "end_time" => "18:00", "min_notice_hours" => 2, "max_days_ahead" => 14,
      "location" => ""
    }.freeze
    REMINDER_DEFAULTS = {
      "client_offsets" => [ 24, 1 ], "whatsapp_template_id" => nil, "no_show_template_id" => nil,
      "email_enabled" => true, "staff_offset_minutes" => 60, "daily_summary" => true, "no_show_followup" => true
    }.freeze
    LIMIT_DEFAULTS = { "conversation_tokens" => 60_000, "monthly_budget_usd" => 20 }.freeze
    CLIENT_OFFSET_OPTIONS = [ 48, 24, 4, 2, 1 ].freeze
    MAX_PILOT_NUMBERS = 20
    TIME_FORMAT = /\A([01]\d|2[0-3]):[0-5]\d\z/

    attr_reader :tenant

    def initialize(tenant)
      @tenant = tenant
    end

    def raw = (tenant.settings || {})["ai_agent"] || {}

    def enabled? = ActiveModel::Type::Boolean.new.cast(raw["enabled"]) == true

    # Puede responder de verdad: activado, con información del negocio y clave de OpenAI.
    def active? = enabled? && business_info.present? && OpenaiClient.configured?

    def assistant_name = raw["assistant_name"].presence || "Asistente de #{tenant.name}"

    # Responsable de las oportunidades que abre el asistente para contactos sin
    # dueño (leads nuevos de WhatsApp). Sin elegir: el primer administrador activo.
    def default_owner
      staff = tenant.users.kept.where(active: true, role: %w[admin manager consultant])
      staff.find_by(id: raw["default_owner_id"]) || staff.where(role: "admin").order(:id).first
    end
    def business_info  = raw["business_info"].to_s.strip
    def faq            = raw["faq"].to_s.strip
    def tone           = raw["tone"].presence || DEFAULTS["tone"]
    def sales_process  = raw["sales_process"].presence || DEFAULTS["sales_process"]
    def qualification  = raw["qualification"].presence || DEFAULTS["qualification"]
    def handoff_rules  = raw["handoff_rules"].presence || DEFAULTS["handoff_rules"]
    def privacy_notice = raw["privacy_notice"].presence || DEFAULTS["privacy_notice"]

    # Sin definir: sí se pide la autorización (Ley 1581).
    def consent_required? = raw["consent_required"].nil? || ActiveModel::Type::Boolean.new.cast(raw["consent_required"]) == true

    def pilot_numbers = Array(raw["pilot_numbers"])
    def pilot? = pilot_numbers.any?

    # En piloto solo responde a los números de la lista.
    def pilot_allows?(number)
      !pilot? || pilot_numbers.include?(WhatsappPhone.normalize_to_e164(number))
    end

    def calendar
      CALENDAR_DEFAULTS.merge((raw["calendar"] || {}).compact)
    end

    def reminders
      REMINDER_DEFAULTS.merge(raw["reminders"] || {})
    end

    def limits
      LIMIT_DEFAULTS.merge((raw["limits"] || {}).compact)
    end

    # Plantilla aprobada (o sin sincronizar) del catálogo, o nil.
    def reminder_template(key = "whatsapp_template_id")
      id = reminders[key]
      id.present? ? tenant.whatsapp_templates.active.find_by(id: id) : nil
    end

    # La agenda funciona: hay calendario y cuenta de servicio de Google.
    def calendar_active? = calendar["calendar_id"].present? && GoogleCalendar.configured?

    def update!(attrs)
      attrs = attrs.to_h.stringify_keys
      next_config = raw.dup
      if attrs.key?("default_owner_id")
        id = attrs["default_owner_id"].presence
        if id && !tenant.users.kept.where(active: true, role: %w[admin manager consultant]).exists?(id: id)
          raise ArgumentError, "El asesor por defecto no existe o no está activo."
        end

        next_config["default_owner_id"] = id&.to_s
      end
      next_config["calendar"] = normalize_calendar(attrs["calendar"]) if attrs.key?("calendar")
      next_config["reminders"] = normalize_reminders(attrs["reminders"]) if attrs.key?("reminders")
      next_config["pilot_numbers"] = normalize_pilot_numbers(attrs["pilot_numbers"]) if attrs.key?("pilot_numbers")
      next_config["limits"] = normalize_limits(attrs["limits"]) if attrs.key?("limits")
      next_config["enabled"] = ActiveModel::Type::Boolean.new.cast(attrs["enabled"]) == true if attrs.key?("enabled")
      if attrs.key?("consent_required")
        next_config["consent_required"] = ActiveModel::Type::Boolean.new.cast(attrs["consent_required"]) == true
      end
      TEXT_FIELDS.each do |field|
        next unless attrs.key?(field)

        value = attrs[field].to_s.strip
        raise ArgumentError, "El campo «#{field}» es demasiado largo." if value.length > MAX_LENGTH

        next_config[field] = value
      end
      if next_config["enabled"] && next_config["business_info"].to_s.strip.blank?
        raise ArgumentError, "Para activar el asistente primero escribe la información del negocio."
      end

      tenant.update!(settings: (tenant.settings || {}).merge("ai_agent" => next_config))
    end

    HUMAN_CHAT_WINDOW = 7.days

    # Chats con WhatsApp donde el asistente no responde porque un asesor los atiende.
    def paused_chats
      chat_contacts.where.not(whatsapp_automation_paused_at: nil)
    end

    # Chats donde una persona del equipo escribió en los últimos días.
    def human_chats(since: HUMAN_CHAT_WINDOW.ago)
      tenant.contacts.kept.where(
        id: tenant.whatsapp_messages.direction_out.where(automated: false, created_at: since..).select(:contact_id)
      )
    end

    # Pausa (paused: true) o reanuda el asistente en bloque. Devuelve cuántos chats cambió.
    def set_paused!(scope, paused:)
      target = paused ? scope.where(whatsapp_automation_paused_at: nil) : scope.where.not(whatsapp_automation_paused_at: nil)
      target.update_all(whatsapp_automation_paused_at: paused ? Time.current : nil, updated_at: Time.current)
    end

    def chat_contacts
      tenant.contacts.kept.where(id: tenant.whatsapp_messages.select(:contact_id))
    end

    def normalize_calendar(input)
      input = (input || {}).to_h.stringify_keys.slice(*CALENDAR_DEFAULTS.keys)
      cal = calendar.merge(input)
      cal["calendar_id"] = cal["calendar_id"].to_s.strip
      cal["location"] = cal["location"].to_s.strip.truncate(300)
      cal["duration_minutes"] = cal["duration_minutes"].to_i.clamp(15, 240)
      cal["min_notice_hours"] = cal["min_notice_hours"].to_i.clamp(0, 168)
      cal["max_days_ahead"] = cal["max_days_ahead"].to_i.clamp(1, 60)
      cal["work_days"] = Array(cal["work_days"]).map(&:to_i).select { |d| d.between?(0, 6) }.uniq.sort
      raise ArgumentError, "Elige al menos un día de atención." if cal["work_days"].empty?
      %w[start_time end_time].each do |k|
        raise ArgumentError, "La hora debe tener formato HH:MM (ej. 08:00)." unless cal[k].to_s.match?(TIME_FORMAT)
      end
      raise ArgumentError, "La hora de cierre debe ser después de la de inicio." if cal["end_time"] <= cal["start_time"]

      cal
    end

    # Acepta lista o texto separado por comas/saltos de línea; celulares de
    # Colombia sin indicativo (300 123 4567) quedan como +57.
    def normalize_pilot_numbers(input)
      raw_numbers = Array(input).flat_map { |value| value.to_s.split(/[,;\n]/) }
      numbers = raw_numbers.map(&:strip).compact_blank.map do |number|
        e164 = WhatsappPhone.normalize_to_e164(number)
        raise ArgumentError, "El número «#{number}» no es válido." unless Phonelib.valid?(e164)

        e164
      end.uniq
      raise ArgumentError, "Máximo #{MAX_PILOT_NUMBERS} números en el piloto." if numbers.size > MAX_PILOT_NUMBERS

      numbers
    end

    # 0 = sin tope. Montos con dos decimales.
    def normalize_limits(input)
      input = (input || {}).to_h.stringify_keys.slice(*LIMIT_DEFAULTS.keys)
      lim = limits.merge(input)
      tokens = Integer(lim["conversation_tokens"].to_s, exception: false)
      budget = Float(lim["monthly_budget_usd"].to_s, exception: false)
      raise ArgumentError, "El tope por conversación debe ser un número de tokens." if tokens.nil? || tokens.negative?
      raise ArgumentError, "El presupuesto mensual debe ser un valor en dólares." if budget.nil? || budget.negative?

      { "conversation_tokens" => tokens.clamp(0, 2_000_000), "monthly_budget_usd" => budget.clamp(0, 100_000).round(2) }
    end

    def normalize_reminders(input)
      input = (input || {}).to_h.stringify_keys.slice(*REMINDER_DEFAULTS.keys)
      rem = reminders.merge(input)
      bool = ActiveModel::Type::Boolean.new
      rem["client_offsets"] = Array(rem["client_offsets"]).map(&:to_i).select { |h| CLIENT_OFFSET_OPTIONS.include?(h) }
                                                                     .uniq.sort.reverse
      %w[email_enabled daily_summary no_show_followup].each { |k| rem[k] = bool.cast(rem[k]) == true }
      rem["staff_offset_minutes"] = rem["staff_offset_minutes"].to_i.clamp(0, 1440)
      %w[whatsapp_template_id no_show_template_id].each do |k|
        rem[k] = rem[k].presence&.to_s
        next if rem[k].nil? || tenant.whatsapp_templates.active.exists?(id: rem[k])

        raise ArgumentError, "La plantilla elegida no existe o está desactivada."
      end
      rem
    end

    # Lo que cambia las respuestas del asistente: textos efectivos (con los
    # valores por defecto) y si pide autorización. Base de AiAgentConfigVersion.
    def version_content
      TEXT_FIELDS.index_with { |field| public_send(field) }.merge("consent_required" => consent_required?)
    end

    def as_json(*)
      {
        "enabled" => enabled?, "active" => active?, "assistant_name" => assistant_name,
        "business_info" => business_info, "faq" => faq, "tone" => tone, "sales_process" => sales_process,
        "qualification" => qualification,
        "handoff_rules" => handoff_rules, "privacy_notice" => privacy_notice,
        "consent_required" => consent_required?, "pilot_numbers" => pilot_numbers, "openai_configured" => OpenaiClient.configured?,
        "model" => OpenaiClient.model_name, "defaults" => DEFAULTS,
        "default_owner_id" => raw["default_owner_id"], "default_owner_name" => default_owner&.name,
        "paused_chats" => paused_chats.count, "human_chats" => human_chats.count,
        "calendar" => calendar, "calendar_active" => calendar_active?, "reminders" => reminders, "limits" => limits,
        "google_configured" => GoogleCalendar.configured?,
        "service_account_email" => GoogleCalendar.service_account_email
      }
    end
  end
end
