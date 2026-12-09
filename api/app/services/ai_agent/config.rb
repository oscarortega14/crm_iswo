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
  #   knowledge        — base de conocimiento (RFC-001 v2 del asistente §10 y
  #                      §15): { owner_id, review_days, sections: { business_info
  #                      | faq | sales_process => { source, validated_at,
  #                      validated_by_name } } }. Responsable, fuente y fecha de
  #                      validación por apartado; cambiar el texto de un
  #                      apartado borra su validación.
  #   lead_criteria    — criterios de frío / tibio / caliente (RFC-001 v2 del
  #                      asistente §7): { cold, warm, hot, validated_at,
  #                      validated_by_name }. Se usan siempre; «validated_*»
  #                      registra que comercial los revisó (se borra si cambia
  #                      un texto).
  #   objections       — respuestas a objeciones (RFC-001 v2 del asistente §6 y
  #                      §18): [{ key, trigger, response, reframe, validation_note,
  #                      approved_at, approved_by_id, approved_by_name }]. Solo
  #                      las aprobadas por dirección llegan al asistente. Si el
  #                      texto cambia, la aprobación anterior no vale: queda sin
  #                      aprobar o aprobada de nuevo por quien guarda.
  #
  # Agenda (fase 2, AiAgent::Scheduler) en settings["ai_agent"]["calendar"]:
  #   calendar_id, duration_minutes, work_days (0=domingo…6), start_time,
  #   end_time, min_notice_hours, max_days_ahead, location
  #
  # Recordatorios (fase 3, AiAgent::AppointmentReminders) en ["reminders"]:
  #   client_offsets (horas antes), whatsapp_template_id, no_show_template_id,
  #   email_enabled, staff_offset_minutes, daily_summary, no_show_followup,
  #   post_demo_followup, post_demo_template_id, post_demo_hours (horas después
  #   de terminar la cita realizada en que pregunta qué le pareció)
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
      "email_enabled" => true, "staff_offset_minutes" => 60, "daily_summary" => true, "no_show_followup" => true,
      "post_demo_followup" => true, "post_demo_template_id" => nil, "post_demo_hours" => 2
    }.freeze
    # per_minute: respuestas por número por minuto; spike_per_minute: mensajes
    # por minuto (todo el tenant) desde los que se avisa de un pico (§16).
    # handoff_resume_hours: horas de atención sin respuesta del asesor tras
    # las que el asistente retoma un chat que pasó (AiAgent::HandoffResume);
    # 0 = nunca.
    LIMIT_DEFAULTS = { "conversation_tokens" => 60_000, "monthly_budget_usd" => 20, "per_minute" => 5,
                       "spike_per_minute" => 30, "handoff_resume_hours" => 2 }.freeze
    MAX_HANDOFF_RESUME_HOURS = 40
    # RFC-001 v2 del asistente §7 (orientativos hasta validarlos con comercial).
    CRITERIA_DEFAULTS = {
      "cold" => "Curiosidad general, sin norma, sin plazo ni rol de decisión. Acción: nutrir; no pasar a un asesor.",
      "warm" => "Necesidad clara o norma vigente, pero sin plazo ni decisor. Acción: registrar y ofrecer la demo.",
      "hot"  => "Necesidad, decisor o plazo definido (por ejemplo, una auditoría próxima). Acción: avisar al " \
                "asesor de inmediato, sin cortar la conversación."
    }.freeze
    CRITERIA_LEVELS = CRITERIA_DEFAULTS.keys.freeze
    KNOWLEDGE_SECTIONS = %w[business_info faq sales_process].freeze
    KNOWLEDGE_REVIEW_DAYS = 90
    SOURCE_MAX_LENGTH = 500
    CRITERIA_MAX_LENGTH = 1_000
    # Las cinco objeciones del RFC-001 v2 del asistente §6 con el texto que
    # dirección aprobó en la validación comercial del 19/11/2026 (§18). Solo se
    # corrigieron erratas y el trato (tú). Siguen sin marca de aprobación: el
    # asistente las usa cuando un admin las aprueba en Ajustes → Asistente IA.
    APPROVED_NOTE = "Validación comercial del 19/11/2026, aprobada por Frank Fajardo Romo (CEO)."
    DEFAULT_OBJECTIONS = [
      { "key" => "caro", "trigger" => "Es caro",
        "response" => "Entiendo que la inversión debe justificarse. Además del valor del software, conviene evaluar " \
                      "el tiempo dedicado a consolidar información, preparar auditorías y controlar documentos. " \
                      "Podemos coordinar una conversación para revisar los beneficios esperados en tu organización " \
                      "y ajustar el proyecto a tus posibilidades.",
        "reframe" => "", "validation_note" => APPROVED_NOTE },
      { "key" => "excel", "trigger" => "Ya usamos Excel",
        "response" => "Excel puede ser útil para tareas puntuales. SIG ISWO automatiza con inteligencia artificial " \
                      "más de 100 flujos de trabajo integrados y centralizados, con responsables, plazos y " \
                      "recordatorios: documentos, indicadores, riesgos y planes en una sola plataforma, lo que " \
                      "facilita la trazabilidad y la preparación de auditorías.",
        "reframe" => "¿Te gustaría conocer cómo funciona en una demostración?",
        "validation_note" => APPROVED_NOTE },
      { "key" => "otro_software", "trigger" => "Ya tenemos otro software",
        "response" => "Perfecto. La mayoría de nuestros clientes ya tuvieron otro software. Nos diferenciamos por " \
                      "nuestro soporte profesional humano, la adaptabilidad, la inteligencia artificial integrada y " \
                      "porque no cobramos por número de usuarios.",
        "reframe" => "",
        "validation_note" => "#{APPROVED_NOTE} «Soporte en tiempo real» se cambió por «soporte profesional " \
                             "humano», como en la definición de soporte aprobada." },
      { "key" => "no_es_el_momento", "trigger" => "No es el momento",
        "response" => "Lo comprendo. Si te parece, podemos programar una demostración o retomar la conversación en " \
                      "la fecha que prefieras. También puedo consultar con un asesor si hay un diagnóstico inicial " \
                      "disponible sin costo.",
        "reframe" => "", "validation_note" => APPROVED_NOTE },
      { "key" => "consultar", "trigger" => "Lo tengo que consultar",
        "response" => "Claro. Puedo darte información de SIG ISWO o ayudarte a coordinar una demostración con la " \
                      "persona que participa en la decisión.",
        "reframe" => "", "validation_note" => APPROVED_NOTE }
    ].freeze
    OBJECTION_FIELDS = %w[trigger response reframe validation_note].freeze
    OBJECTION_LIMITS = { "trigger" => 200, "response" => 2_000, "reframe" => 500, "validation_note" => 500 }.freeze
    MAX_OBJECTIONS = 20
    CLIENT_OFFSET_OPTIONS = [ 48, 24, 4, 2, 1 ].freeze
    MAX_PILOT_NUMBERS = 20
    TIME_FORMAT = /\A([01]\d|2[0-3]):[0-5]\d\z/

    attr_reader :tenant

    def initialize(tenant)
      @tenant = tenant
    end

    def raw = (tenant.settings || {})["ai_agent"] || {}

    # Datos operativos que no son instrucciones (no crean versión), p. ej. las
    # fechas de rotación de claves.
    def update_raw!(values)
      tenant.update!(settings: (tenant.settings || {}).merge("ai_agent" => raw.merge(values.stringify_keys)))
    end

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
    # Responsable de seguridad (§16): recibe las alertas de incidentes.
    def security_owner
      id = raw["security_owner_id"].presence
      id && tenant.users.kept.where(active: true, role: %w[admin manager]).find_by(id: id)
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

    # Responsable, fuente y validación de cada apartado. «stale»: nunca
    # validado o validado hace más de review_days.
    def knowledge
      saved = raw["knowledge"] || {}
      review_days = (saved["review_days"].presence || KNOWLEDGE_REVIEW_DAYS).to_i
      owner = knowledge_owner
      sections = KNOWLEDGE_SECTIONS.index_with do |section|
        entry = (saved.dig("sections", section) || {}).slice("source", "validated_at", "validated_by_name")
        validated_at = Time.zone.parse(entry["validated_at"].to_s) if entry["validated_at"].present?
        { "source" => entry["source"].to_s, "validated_at" => entry["validated_at"],
          "validated_by_name" => entry["validated_by_name"],
          "stale" => validated_at.nil? || validated_at < review_days.days.ago }
      end
      { "owner_id" => owner&.id&.to_s, "owner_name" => owner&.name, "review_days" => review_days,
        "sections" => sections }
    end

    def knowledge_owner
      id = raw.dig("knowledge", "owner_id")
      id.present? ? tenant.users.kept.where(active: true).find_by(id: id) : nil
    end

    def lead_criteria
      saved = raw["lead_criteria"] || {}
      CRITERIA_DEFAULTS.to_h { |level, text| [ level, saved[level].presence || text ] }
                       .merge(saved.slice("validated_at", "validated_by_name"))
    end

    # Sin guardar nunca: las del RFC, sin aprobar.
    def objections
      raw.key?("objections") ? Array(raw["objections"]) : DEFAULT_OBJECTIONS.map(&:dup)
    end

    # Las únicas que el asistente usa (RFC §18: solo tras validarlas por escrito).
    def approved_objections
      objections.select { |o| o["approved_at"].present? && o["response"].present? }
    end

    # Plantilla aprobada (o sin sincronizar) del catálogo, o nil.
    def reminder_template(key = "whatsapp_template_id")
      id = reminders[key]
      id.present? ? tenant.whatsapp_templates.active.find_by(id: id) : nil
    end

    # La agenda funciona: hay calendario y cuenta de servicio de Google.
    def calendar_active? = calendar["calendar_id"].present? && GoogleCalendar.configured?

    # user: quien guarda; queda como responsable de las objeciones que apruebe.
    # Acepta un hash (params) o claves sueltas: update!(enabled: true).
    def update!(attrs = {}, user: nil, **fields)
      attrs = attrs.to_h.merge(fields).stringify_keys
      next_config = raw.dup
      if attrs.key?("default_owner_id")
        id = attrs["default_owner_id"].presence
        if id && !tenant.users.kept.where(active: true, role: %w[admin manager consultant]).exists?(id: id)
          raise ArgumentError, "El asesor por defecto no existe o no está activo."
        end

        next_config["default_owner_id"] = id&.to_s
      end
      if attrs.key?("security_owner_id")
        id = attrs["security_owner_id"].presence
        if id && !tenant.users.kept.where(active: true, role: %w[admin manager]).exists?(id: id)
          raise ArgumentError, "El responsable de seguridad debe ser un admin o manager activo."
        end

        next_config["security_owner_id"] = id&.to_s
      end
      next_config["calendar"] = normalize_calendar(attrs["calendar"]) if attrs.key?("calendar")
      next_config["reminders"] = normalize_reminders(attrs["reminders"]) if attrs.key?("reminders")
      next_config["pilot_numbers"] = normalize_pilot_numbers(attrs["pilot_numbers"]) if attrs.key?("pilot_numbers")
      next_config["limits"] = normalize_limits(attrs["limits"]) if attrs.key?("limits")
      next_config["objections"] = normalize_objections(attrs["objections"], user) if attrs.key?("objections")
      next_config["lead_criteria"] = normalize_criteria(attrs["lead_criteria"], user) if attrs.key?("lead_criteria")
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
      next_config["knowledge"] = normalize_knowledge(attrs["knowledge"], next_config, user)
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
      target.update_all(whatsapp_automation_paused_at: paused ? Time.current : nil,
                        whatsapp_automation_pause_reason: ("manual" if paused), updated_at: Time.current)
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

      per_minute = Integer(lim["per_minute"].to_s, exception: false)
      spike = Integer(lim["spike_per_minute"].to_s, exception: false)
      raise ArgumentError, "El límite por minuto debe ser un número entero." if per_minute.nil? || per_minute.negative?
      raise ArgumentError, "El umbral de pico debe ser un número entero." if spike.nil? || spike.negative?

      resume = Integer(lim["handoff_resume_hours"].to_s, exception: false)
      if resume.nil? || resume.negative?
        raise ArgumentError, "Las horas para retomar un chat deben ser un número entero (0 = nunca)."
      end

      { "conversation_tokens" => tokens.clamp(0, 2_000_000), "monthly_budget_usd" => budget.clamp(0, 100_000).round(2),
        "per_minute" => per_minute.clamp(0, 60), "spike_per_minute" => spike.clamp(0, 10_000),
        "handoff_resume_hours" => resume.clamp(0, MAX_HANDOFF_RESUME_HOURS) }
    end

    # Conserva la aprobación solo si la objeción sigue aprobada y su texto no
    # cambió: lo aprobado es exactamente lo que dirección leyó.
    def normalize_objections(input, user)
      list = Array(input).map { |o| o.respond_to?(:to_unsafe_h) ? o.to_unsafe_h : o.to_h }.map(&:stringify_keys)
      raise ArgumentError, "Máximo #{MAX_OBJECTIONS} objeciones." if list.size > MAX_OBJECTIONS

      previous = objections.index_by { |o| o["key"] }
      bool = ActiveModel::Type::Boolean.new
      list.filter_map do |item|
        entry = OBJECTION_FIELDS.index_with { |f| item[f].to_s.strip }
        next if entry.values.all?(&:blank?)

        OBJECTION_LIMITS.each do |field, max|
          raise ArgumentError, "El texto de la objeción «#{entry['trigger'].truncate(40)}» es demasiado largo." if entry[field].length > max
        end
        raise ArgumentError, "Cada objeción necesita lo que dice el cliente y la respuesta." if entry["trigger"].blank? || entry["response"].blank?

        key = item["key"].to_s.strip.presence&.gsub(/[^a-z0-9_-]/i, "")&.first(40).presence || SecureRandom.hex(4)
        before = previous[key]
        approval =
          if !bool.cast(item["approved"])
            {}
          elsif before && before["approved_at"].present? && OBJECTION_FIELDS.all? { |f| before[f].to_s == entry[f] }
            before.slice("approved_at", "approved_by_id", "approved_by_name")
          else
            { "approved_at" => Time.current.iso8601, "approved_by_id" => user&.id&.to_s, "approved_by_name" => user&.name }
          end
        { "key" => key }.merge(entry).merge(approval)
      end.uniq { |o| o["key"] }
    end

    # Un apartado cuyo texto cambió pierde su validación, salvo que en el mismo
    # guardado se valide de nuevo (queda a nombre de quien guarda).
    def normalize_knowledge(input, next_config, user)
      saved = (raw["knowledge"] || {}).deep_dup
      changed = KNOWLEDGE_SECTIONS.select { |section| next_config[section].to_s != raw[section].to_s }
      return saved.presence if input.nil? && changed.empty?

      input = input.respond_to?(:to_unsafe_h) ? input.to_unsafe_h : input.to_h
      input = input.deep_stringify_keys
      if input.key?("owner_id")
        id = input["owner_id"].presence
        raise ArgumentError, "El responsable no existe o no está activo." if id && !tenant.users.kept.where(active: true).exists?(id: id)

        saved["owner_id"] = id&.to_s
      end
      saved["review_days"] = input["review_days"].to_i.clamp(7, 730) if input["review_days"].present?

      sections = saved["sections"] || {}
      bool = ActiveModel::Type::Boolean.new
      KNOWLEDGE_SECTIONS.each do |section|
        entry = (sections[section] || {}).dup
        given = input.dig("sections", section)
        if given
          source = given["source"].to_s.strip
          raise ArgumentError, "La fuente es demasiado larga." if source.length > SOURCE_MAX_LENGTH

          entry["source"] = source
        end
        validate_now = given && bool.cast(given["validated"])
        if given && !validate_now
          entry.except!("validated_at", "validated_by_name")
        elsif changed.include?(section) && !validate_now
          entry.except!("validated_at", "validated_by_name")
        elsif validate_now && (entry["validated_at"].blank? || changed.include?(section) || given["revalidate"])
          entry.merge!("validated_at" => Time.current.iso8601, "validated_by_name" => user&.name)
        end
        sections[section] = entry
      end
      saved.merge("sections" => sections)
    end

    # La marca «validados con comercial» se conserva solo si los textos no
    # cambiaron; si cambian, queda validado por quien guarda o sin validar.
    def normalize_criteria(input, user)
      input = (input.respond_to?(:to_unsafe_h) ? input.to_unsafe_h : input.to_h).stringify_keys
      texts = CRITERIA_LEVELS.to_h { |level| [ level, input[level].to_s.strip ] }
      raise ArgumentError, "Escribe el criterio de cada nivel." if texts.values.any?(&:blank?)
      raise ArgumentError, "El criterio es demasiado largo." if texts.values.any? { |t| t.length > CRITERIA_MAX_LENGTH }

      before = lead_criteria
      unchanged = CRITERIA_LEVELS.all? { |level| before[level] == texts[level] }
      validation =
        if !ActiveModel::Type::Boolean.new.cast(input["validated"])
          {}
        elsif unchanged && before["validated_at"].present?
          before.slice("validated_at", "validated_by_name")
        else
          { "validated_at" => Time.current.iso8601, "validated_by_name" => user&.name }
        end
      texts.merge(validation)
    end

    def normalize_reminders(input)
      input = (input || {}).to_h.stringify_keys.slice(*REMINDER_DEFAULTS.keys)
      rem = reminders.merge(input)
      bool = ActiveModel::Type::Boolean.new
      rem["client_offsets"] = Array(rem["client_offsets"]).map(&:to_i).select { |h| CLIENT_OFFSET_OPTIONS.include?(h) }
                                                                     .uniq.sort.reverse
      %w[email_enabled daily_summary no_show_followup post_demo_followup].each { |k| rem[k] = bool.cast(rem[k]) == true }
      rem["post_demo_hours"] = rem["post_demo_hours"].to_i.clamp(1, 72)
      rem["staff_offset_minutes"] = rem["staff_offset_minutes"].to_i.clamp(0, 1440)
      %w[whatsapp_template_id no_show_template_id post_demo_template_id].each do |k|
        rem[k] = rem[k].presence&.to_s
        next if rem[k].nil? || tenant.whatsapp_templates.active.exists?(id: rem[k])

        raise ArgumentError, "La plantilla elegida no existe o está desactivada."
      end
      rem
    end

    # Lo que cambia las respuestas del asistente: textos efectivos (con los
    # valores por defecto) y si pide autorización. Base de AiAgentConfigVersion.
    def version_content
      TEXT_FIELDS.index_with { |field| public_send(field) }
                 .merge("consent_required" => consent_required?, "objections" => objections_text,
                        "lead_criteria" => criteria_text, "knowledge" => knowledge_text)
    end

    # Responsable y, por apartado, fuente y validación (RFC §10).
    LABELS = { "business_info" => "Información del negocio", "faq" => "Preguntas frecuentes",
               "sales_process" => "Proceso comercial" }.freeze
    def knowledge_text
      k = knowledge
      lines = [ "Responsable: #{k['owner_name'] || 'sin definir'}" ]
      k["sections"].each do |section, entry|
        validated = entry["validated_at"] ? "validada el #{entry['validated_at'].to_s.first(10)} por #{entry['validated_by_name'] || 'sin nombre'}" : "sin validar"
        lines << "#{LABELS[section]}: fuente #{entry['source'].presence || 'sin indicar'}; #{validated}"
      end
      lines.join("\n")
    end

    def criteria_text
      c = lead_criteria
      "Frío: #{c['cold']}\nTibio: #{c['warm']}\nCaliente: #{c['hot']}"
    end

    # Texto legible de las objeciones aprobadas para el historial de versiones
    # (el asistente solo ve estas; las demás no cambian sus respuestas).
    def objections_text
      approved_objections.map do |o|
        line = "«#{o['trigger']}» → #{o['response']}"
        line += " Pregunta: #{o['reframe']}" if o["reframe"].present?
        "#{line} (aprobada por #{o['approved_by_name'] || 'sin nombre'}, #{o['approved_at'].to_s.first(10)})"
      end.join("\n")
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
        "security_owner_id" => security_owner&.id&.to_s, "security_owner_name" => security_owner&.name,
        "paused_chats" => paused_chats.count, "human_chats" => human_chats.count,
        "calendar" => calendar, "calendar_active" => calendar_active?, "reminders" => reminders, "limits" => limits,
        "objections" => objections, "lead_criteria" => lead_criteria, "knowledge" => knowledge, "criteria_defaults" => CRITERIA_DEFAULTS,
        "google_configured" => GoogleCalendar.configured?,
        "service_account_email" => GoogleCalendar.service_account_email
      }
    end
  end
end
