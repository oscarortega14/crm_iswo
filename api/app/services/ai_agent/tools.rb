# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::Tools — acciones que el asistente puede ejecutar en el CRM
  # ==========================================================================
  # Cada herramienta se describe para OpenAI (DEFINITIONS) y se ejecuta con
  # #call(name, args). En modo prueba (dry_run, pantalla «Probar asistente»)
  # no se toca nada: solo se describe lo que se habría hecho.
  #
  # Fase 1: calificar_lead, guardar_datos_contacto, pasar_a_asesor, no_contactar,
  # registrar_referido y registrar_autorizacion_datos (Ley 1581).
  # Fase 2 (si la agenda está activa, AiAgent::Scheduler): consultar_disponibilidad,
  # agendar_cita, reprogramar_cita, cancelar_cita.
  # ==========================================================================
  class Tools
    TEMPERATURES = %w[cold warm hot].freeze
    CONTACT_FIELDS = {
      "nombre" => :first_name, "apellido" => :last_name, "correo" => :email,
      "empresa" => :company_name, "cargo" => :job_title, "ciudad" => :city
    }.freeze

    # Por qué pasó a un asesor (RFC-001 v2 del asistente §9): los primeros los
    # elige el modelo; los últimos los pone el sistema (precio_no_aprobado:
    # AiAgent::PriceGuard; frase_no_aprobada: AiAgent::ClaimGuard).
    HANDOFF_TYPES = {
      "pidio_asesor" => "Pidió una persona",
      "compra_o_cotizacion" => "Compra o cotización",
      "molesto" => "Cliente molesto",
      "sin_informacion" => "Sin información",
      "agenda" => "Agendar",
      "datos_personales" => "Datos personales",
      "otro" => "Otro",
      "promesa" => "Prometió un asesor",
      "multimedia" => "Audio o archivo",
      "falla_ia" => "Falla del asistente",
      "precio_no_aprobado" => "Precio no aprobado",
      "frase_no_aprobada" => "Frase no aprobada",
      "tope_conversacion" => "Tope de la conversación",
      "tope_mensual" => "Tope de costo del mes"
    }.freeze
    MODEL_HANDOFF_TYPES = %w[pidio_asesor compra_o_cotizacion molesto sin_informacion agenda datos_personales
                             otro].freeze

    # Tipo conocido o «otro» (el modelo puede inventar uno).
    def self.handoff_type(value)
      HANDOFF_TYPES.key?(value.to_s) ? value.to_s : "otro"
    end

    DEFINITIONS = [
      {
        type: "function",
        function: {
          name: "calificar_lead",
          description: "Registra en el CRM qué tan interesado está el cliente y lo que se sabe de él. Úsala " \
                       "cuando aprendas algo nuevo de su necesidad, urgencia, presupuesto o poder de decisión.",
          parameters: {
            type: "object",
            properties: {
              temperatura: { type: "string", enum: TEMPERATURES,
                             description: "cold = frío, warm = tibio, hot = caliente, según los criterios " \
                                          "de calificación de tus instrucciones" },
              resumen: { type: "string", description: "Una o dos frases con lo que necesita el cliente" },
              necesidad: { type: "string" },
              urgencia: { type: "string" },
              presupuesto: { type: "string" },
              decisor: { type: "string", description: "Si es quien decide o quién decide" },
              intencion: { type: "string", description: "Qué quiere hacer ahora el cliente, en pocas palabras " \
                                                         "(p. ej. «pedir cotización», «agendar demo», «solo explorar»)" },
              fecha_decision: { type: "string", description: "Cuándo piensa decidir, si lo dijo (AAAA-MM-DD)" }
            },
            required: %w[temperatura resumen]
          }
        }
      },
      {
        type: "function",
        function: {
          name: "guardar_datos_contacto",
          description: "Guarda en el CRM datos que el cliente te dio (nombre, correo, empresa…). Solo datos " \
                       "que el cliente escribió explícitamente.",
          parameters: {
            type: "object",
            properties: CONTACT_FIELDS.keys.index_with { { type: "string" } }
          }
        }
      },
      {
        type: "function",
        function: {
          name: "pasar_a_asesor",
          description: "Pasa la conversación a una persona del equipo y deja de responder en este chat. " \
                       "Úsala según las reglas de derivación, o si el cliente quiere agendar una reunión.",
          parameters: {
            type: "object",
            properties: {
              tipo: { type: "string", enum: MODEL_HANDOFF_TYPES,
                      description: "pidio_asesor = pidió hablar con una persona; compra_o_cotizacion = quiere " \
                                   "comprar o pide cotización, descuento o condiciones; molesto = está molesto; " \
                                   "sin_informacion = preguntó algo que no está en la información del negocio; " \
                                   "agenda = quiere agendar y tú no puedes; datos_personales = pide borrar sus " \
                                   "datos o retira la autorización; otro = cualquier otro motivo" },
              motivo: { type: "string", description: "Por qué se pasa a un asesor, en una frase" }
            },
            required: %w[tipo motivo]
          }
        }
      },
      {
        type: "function",
        function: {
          name: "registrar_referido",
          description: "Registra en el CRM a una persona o empresa que el cliente te recomendó, para que un asesor " \
                       "la contacte. Úsala una vez por cada recomendación, con los datos que el cliente te dio.",
          parameters: {
            type: "object",
            properties: {
              nombre: { type: "string", description: "Nombre de la persona recomendada" },
              empresa: { type: "string" },
              telefono: { type: "string", description: "Celular con indicativo si lo dio" },
              correo: { type: "string" },
              nota: { type: "string", description: "Qué necesita o por qué lo recomienda, en una frase" }
            },
            required: %w[nombre]
          }
        }
      },
      {
        type: "function",
        function: {
          name: "no_contactar",
          description: "Registra que el cliente no quiere recibir más mensajes de WhatsApp. Úsala SOLO si lo pide " \
                       "claramente (p. ej. «no me escriban más», «sáquenme de la lista»); un «no» a una pregunta " \
                       "o «no me interesa» no es una baja. Después despídete en una frase y no vuelvas a escribir.",
          parameters: { type: "object", properties: {} }
        }
      }
    ].freeze

    # Autorización de datos personales (Ley 1581): sin ella no se guardan datos,
    # no se agenda ni se registran referidos (AiAgent::Config#consent_required?).
    CONSENT_DEFINITION = {
      type: "function",
      function: {
        name: "registrar_autorizacion_datos",
        description: "Registra la respuesta del cliente al aviso de tratamiento de datos personales. Úsala solo " \
                     "cuando responda a ese aviso: acepta=true si autoriza, false si no.",
        parameters: {
          type: "object",
          properties: { acepta: { type: "boolean" } },
          required: %w[acepta]
        }
      }
    }.freeze
    HANDOFF_REMINDER_AFTER = 1.hour

    NEEDS_CONSENT = %w[calificar_lead guardar_datos_contacto registrar_referido agendar_cita reprogramar_cita].freeze

    # Herramientas que solo consultan: no cambian nada en el CRM ni en la agenda.
    READ_ONLY = %w[consultar_disponibilidad].freeze

    CALENDAR_DEFINITIONS = [
      {
        type: "function",
        function: {
          name: "consultar_disponibilidad",
          description: "Devuelve los próximos horarios libres para una reunión. Úsala antes de proponer horarios; " \
                       "nunca inventes horarios.",
          parameters: {
            type: "object",
            properties: {
              desde: { type: "string", description: "Fecha desde la que buscar (AAAA-MM-DD), si el cliente pidió un día" }
            }
          }
        }
      },
      {
        type: "function",
        function: {
          name: "agendar_cita",
          description: "Agenda la reunión cuando el cliente ya eligió un horario. El inicio debe ser uno de los que " \
                       "devolvió consultar_disponibilidad en este mismo turno: si no lo tienes, vuelve a consultarla " \
                       "primero (con «desde» = el día elegido).",
          parameters: {
            type: "object",
            properties: {
              inicio: { type: "string", description: "Inicio exacto, tal como lo devolvió consultar_disponibilidad (ISO 8601)" },
              motivo: { type: "string", description: "Tema de la reunión en una frase" }
            },
            required: %w[inicio]
          }
        }
      },
      {
        type: "function",
        function: {
          name: "reprogramar_cita",
          description: "Mueve la próxima cita del cliente a otro horario libre (de consultar_disponibilidad).",
          parameters: {
            type: "object",
            properties: { nuevo_inicio: { type: "string", description: "Nuevo inicio exacto (ISO 8601)" } },
            required: %w[nuevo_inicio]
          }
        }
      },
      {
        type: "function",
        function: {
          name: "cancelar_cita",
          description: "Cancela la próxima cita del cliente, solo si él lo pide explícitamente.",
          parameters: { type: "object", properties: {} }
        }
      }
    ].freeze

    # consent_blocked: alguna acción se bloqueó por falta de autorización; el
    # Responder agrega entonces el aviso textual a la respuesta.
    # last_blocked: la última llamada fue una de esas.
    # last_failed / last_error: la última llamada falló (Google Calendar,
    # horario ocupado…); en Actividad se ve como «No pudo…» con el error, que
    # no va al modelo (no debe repetírselo al cliente).
    attr_reader :handoff, :opt_out, :consent_blocked, :last_blocked, :last_failed, :last_error

    # notice_shown: el último mensaje del asistente al cliente incluye el aviso
    # de autorización; solo entonces se puede registrar que aceptó.
    def initialize(contact:, opportunity:, dry_run: false, scheduler: nil, trigger_message: nil, notice_shown: false)
      @contact     = contact
      @opportunity = opportunity
      @dry_run     = dry_run
      @scheduler   = scheduler
      @trigger_message = trigger_message
      @notice_shown = notice_shown
      @handoff     = false
      @opt_out     = false
      @consent_blocked = false
      @last_blocked = false
      @last_failed = false
    end

    def definitions
      list = @scheduler ? DEFINITIONS + CALENDAR_DEFINITIONS : DEFINITIONS
      list = with_custom_fields(list)
      consent_required? ? list + [ CONSENT_DEFINITION ] : list
    end

    # ---- Campos personalizados del tenant (RFC-001 v2 §7) ---------------------
    # Los campos de Ajustes → Campos (p. ej. sector, normas de interés, tamaño
    # de la empresa) se agregan como `campos` a guardar_datos_contacto (los del
    # contacto) y a calificar_lead (los de la oportunidad). Así cada tenant
    # define qué datos del lead recoge el asistente, sin tocar código.

    CUSTOM_FIELD_TOOLS = { "contact" => "guardar_datos_contacto", "opportunity" => "calificar_lead" }.freeze

    def custom_field_definitions
      @custom_field_definitions ||= TenantFieldDefinition.where(tenant_id: @contact.tenant_id).active.ordered
                                                         .where(entity: CUSTOM_FIELD_TOOLS.keys).to_a
                                                         .group_by(&:entity)
    end

    def with_custom_fields(list)
      return list if custom_field_definitions.empty?

      list.map do |definition|
        entity = CUSTOM_FIELD_TOOLS.key(definition.dig(:function, :name))
        fields = custom_field_definitions[entity]
        next definition if fields.blank?

        definition.deep_dup.tap do |d|
          d[:function][:parameters][:properties][:campos] = {
            type: "object",
            description: "Otros datos del cliente que el negocio registra. Guarda solo lo que el cliente dijo.",
            properties: fields.to_h { |f| [ f.key, custom_field_schema(f) ] }
          }
        end
      end
    end

    def custom_field_schema(field)
      case field.field_type
      when "number", "currency" then { type: "number", description: field.label }
      when "boolean" then { type: "boolean", description: field.label }
      when "date" then { type: "string", description: "#{field.label} (AAAA-MM-DD)" }
      when "select"
        { type: "string", description: field.label, enum: Array(field.options).map(&:to_s).presence }.compact
      else { type: "string", description: field.label }
      end
    end

    # Valores válidos y nuevos (no pisa lo que ya está): { key => valor }.
    def custom_values(entity, input, current)
      fields = custom_field_definitions[entity].to_a.index_by(&:key)
      input.to_h.each_with_object({}) do |(key, raw), acc|
        field = fields[key.to_s]
        next unless field && current[field.key].blank?

        value = cast_custom_value(field, raw)
        acc[field.key] = value unless value.nil? || value == ""
      end
    end

    def cast_custom_value(field, raw)
      case field.field_type
      when "number", "currency" then raw.is_a?(Numeric) ? raw : Float(raw.to_s.delete(" ,"), exception: false)
      when "boolean" then [ true, false ].include?(raw) ? raw : nil
      when "date" then Date.iso8601(raw.to_s).iso8601 rescue nil
      when "select" then Array(field.options).map(&:to_s).include?(raw.to_s) ? raw.to_s : nil
      else raw.to_s.strip.truncate(255)
      end
    end

    def save_custom_fields(record, entity, input)
      values = custom_values(entity, input, record.custom_fields || {})
      return [] if values.empty?

      record.update!(custom_fields: (record.custom_fields || {}).merge(values)) unless @dry_run
      labels = custom_field_definitions[entity].to_a.index_by(&:key)
      values.keys.map { |k| labels[k].label }
    end

    def consent_required? = @contact.tenant.ai_agent_config.consent_required?

    # Falta la autorización. También en modo prueba, para que la prueba muestre
    # el aviso igual que en WhatsApp (la pantalla envía si ya autorizó).
    def consent_missing?
      consent_required? && !@consent_given && @contact.data_consent_at.nil?
    end

    # El cliente aún no ha visto el aviso: lo agrega el sistema, no el modelo.
    CONSENT_NOTICE_PENDING = "Falta la autorización de datos del cliente: NO se guardó nada. El sistema le mostrará " \
                             "el aviso de autorización al final de tu respuesta: no lo escribas tú, no digas que " \
                             "guardaste sus datos ni que autorizó. Responde breve a lo que dijo."
    # Ya vio el aviso: si su último mensaje lo acepta, falta registrarlo.
    CONSENT_NOT_RECORDED = "Falta la autorización de datos del cliente: NO se guardó nada. Si en su último mensaje " \
                           "aceptó el aviso (aunque solo diga «sí» u «ok»), usa ahora registrar_autorizacion_datos " \
                           "con acepta=true y vuelve a intentarlo. Si no lo aceptó, no guardes sus datos ni digas " \
                           "que autorizó."

    # @return [String] resultado para el modelo (texto corto)
    def call(name, args)
      @last_blocked = false
      @last_failed = false
      @last_error = nil
      if NEEDS_CONSENT.include?(name) && consent_missing?
        return block_for_consent(@notice_shown ? CONSENT_NOT_RECORDED : CONSENT_NOTICE_PENDING)
      end

      case name
      when "calificar_lead"         then qualify(args)
      when "guardar_datos_contacto" then save_contact(args)
      when "pasar_a_asesor"         then hand_off(args)
      when "no_contactar"           then opt_out!
      when "registrar_referido"     then register_referral(args)
      when "registrar_autorizacion_datos" then record_consent(args)
      when "consultar_disponibilidad" then availability(args)
      when "agendar_cita"           then book(args)
      when "reprogramar_cita"       then reschedule(args)
      when "cancelar_cita"          then cancel
      else "Herramienta desconocida: #{name}"
      end
    rescue Scheduler::Unavailable => e
      @last_failed = true
      @last_error = e.message
      "#{e.message} Consulta de nuevo la disponibilidad y ofrece otros horarios."
    rescue GoogleCalendar::Error => e
      @last_failed = true
      Rails.logger.warn("[AiAgent::Tools] #{name}: #{e.message}")
      @last_error = e.message.truncate(300)
      "La agenda no está disponible en este momento. Ofrece que un asesor confirme la reunión (pasar_a_asesor)."
    rescue StandardError => e
      @last_failed = true
      @last_error = "#{e.class}: #{e.message.truncate(240)}"
      Rails.logger.warn("[AiAgent::Tools] #{name}: #{e.class}: #{e.message}")
      "No se pudo completar: #{e.message.truncate(120)}"
    end

    private

    def qualify(args)
      temperature = args["temperatura"].to_s
      return "Temperatura inválida" unless TEMPERATURES.include?(temperature)
      if @dry_run
        custom = args["campos"].is_a?(Hash) ? custom_values("opportunity", args["campos"], {}).keys : []
        return "Calificado como #{temperature} (prueba)#{"; campos: #{custom.join(', ')}" if custom.any?}"
      end
      return "Sin oportunidad abierta para calificar" unless ensure_opportunity!

      previous = @opportunity.temperature
      # La calificación del asistente manda sobre el recálculo por reglas (BANT).
      @opportunity.preserve_temperature_on_bant_recalc = true
      decision_on = decision_date(args["fecha_decision"])
      @opportunity.update!({ temperature: temperature, last_activity_at: Time.current,
                             expected_close_on: decision_on }.compact)
      @opportunity.opportunity_logs.create!(
        tenant: @opportunity.tenant, action: "classify",
        changes_data: LogSanitizer.redact(
          { temperature: temperature, source: "ai_agent", resumen: args["resumen"],
            necesidad: args["necesidad"], urgencia: args["urgencia"], presupuesto: args["presupuesto"],
            decisor: args["decisor"], intencion: args["intencion"].to_s.squish.truncate(120).presence,
            fecha_decision: decision_on&.iso8601 }.compact
        )
      )
      notify_hot_lead(args["resumen"]) if temperature == "hot" && previous != "hot"
      custom = args["campos"].is_a?(Hash) ? save_custom_fields(@opportunity, "opportunity", args["campos"]) : []
      custom.any? ? "Calificado como #{temperature}; guardado: #{custom.join(', ')}" : "Calificado como #{temperature}"
    end

    # Fecha de decisión que dijo el cliente: válida, de hoy en adelante y a
    # menos de dos años (si no, se ignora).
    def decision_date(raw)
      date = Date.iso8601(raw.to_s.strip)
      date if date.between?(Date.current, 2.years.from_now.to_date)
    rescue Date::Error
      nil
    end

    def save_contact(args)
      @placeholder_name = @contact.first_name == Contacts::Merger::WHATSAPP_PLACEHOLDER
      changes = CONTACT_FIELDS.each_with_object({}) do |(key, field), acc|
        value = args[key].to_s.strip
        next if value.blank?
        next if field == :email && !value.match?(URI::MailTo::EMAIL_REGEXP)
        next unless replaceable?(field)

        acc[field] = value
      end
      custom = args["campos"].is_a?(Hash) ? save_custom_fields(@contact, "contact", args["campos"]) : []
      saved = changes.keys.map(&:to_s) + custom
      return "Nada nuevo que guardar" if saved.empty?
      return "Datos guardados (prueba): #{saved.join(', ')}" if @dry_run

      @contact.update!(changes) if changes.any?
      "Datos guardados: #{saved.join(', ')}"
    end

    # No se pisan datos que ya existen, salvo el nombre provisional de WhatsApp.
    def replaceable?(field)
      current = @contact.public_send(field)
      return true if current.blank?

      # Nombre provisional de WhatsApp («Contacto» + dígitos): se reemplaza completo.
      %i[first_name last_name].include?(field) && @placeholder_name
    end

    def hand_off(args)
      @handoff = true
      return "Conversación pasada a un asesor (prueba)" if @dry_run

      @contact.pause_whatsapp_automation!("handoff")
      reason = "(#{HANDOFF_TYPES[self.class.handoff_type(args['tipo'])]}) #{args['motivo']}"
      create_handoff_reminder(reason)
      notify_team(
        kind: "ai_agent_handoff",
        title: "#{@contact.display_name} necesita un asesor",
        body: "El asistente IA pasó la conversación: #{reason.truncate(160)}"
      )
      "Conversación pasada a un asesor. Dile que una persona del equipo le responderá #{AiAgent::OfficeHours.new(@contact.tenant).reply_when} " \
        "y despídete, sin preguntas ni ofrecer más ayuda: no vuelvas a responder en este chat."
    end

    # El asesor ve el pendiente en Recordatorios. Sin autorización de datos no se
    # abre oportunidad, y un recordatorio la exige: queda solo la notificación.
    # Si falla no frena el paso a asesor: el chat ya está en pausa.
    def create_handoff_reminder(reason)
      return if consent_missing?

      opportunity = ensure_opportunity!
      owner = opportunity&.owner_user
      return unless Reminders::StaffRecipient.eligible?(owner)

      subject = "Atender a #{@contact.display_name}"
      return if opportunity.reminders.status_pending.exists?(subject: subject)

      reminder = opportunity.reminders.create!(
        tenant: @contact.tenant, user: owner, remind_at: HANDOFF_REMINDER_AFTER.from_now, channel: "in_app",
        subject: subject, message: "El asistente IA pasó la conversación: #{reason.to_s.truncate(300)}"
      )
      Reminders::DueSchedule.enqueue!(reminder)
    rescue StandardError => e
      Rails.logger.warn("[AiAgent::Tools] recordatorio al pasar a asesor: #{e.class}: #{e.message}")
    end

    # La baja se registra después de enviar la despedida (AiAgent::Responder):
    # con el opt-out ya puesto no se le podría escribir.
    def opt_out!
      @opt_out = true
      return "Baja registrada (prueba)" if @dry_run

      "Baja registrada: despídete en una frase. No vuelvas a escribirle."
    end

    # Evidencia (Ley 1581): fecha y canal en el contacto; texto del aviso y
    # mensaje del cliente en audit_events «contact.data_consent».
    def record_consent(args)
      accepted = ActiveModel::Type::Boolean.new.cast(args["acepta"]) == true
      unless accepted
        return "No autorizó: respeta su decisión. Sigue resolviendo sus dudas, pero no guardes sus datos ni " \
               "agendes; si quiere avanzar, ofrécele hablar con un asesor."
      end
      # Solo vale como respuesta al aviso: el modelo no puede darla por hecha.
      return block_for_consent(CONSENT_NOTICE_PENDING) unless @notice_shown || @contact.data_consent_at

      @consent_given = true
      return "Autorización registrada (prueba)" if @dry_run
      return "Ya tenía la autorización registrada." if @contact.data_consent_at

      @contact.update!(data_consent_at: Time.current, data_consent_source: "ai_agent")
      AuditLogger.record!(
        tenant: @contact.tenant, user: nil, action: "contact.data_consent", entity_type: "Contact",
        entity_id: @contact.id,
        metadata: { source: "ai_agent", channel: "whatsapp", trigger_message_id: @trigger_message&.id,
                    notice: @contact.tenant.ai_agent_config.privacy_notice }.compact
      )
      "Autorización registrada. Agradécele, guarda los datos que ya te dio, califícalo con lo que ya sabes y continúa."
    end

    def block_for_consent(message)
      @consent_blocked = true
      @last_blocked = true
      message
    end

    # ---- Recomendaciones (referidos) --------------------------------------------

    def register_referral(args)
      name  = args["nombre"].to_s.strip
      email = args["correo"].to_s.strip.downcase
      email = "" unless email.match?(URI::MailTo::EMAIL_REGEXP)
      phone = referral_e164(args["telefono"])
      return "Falta el nombre de la persona recomendada." if name.blank?
      if phone.nil? && email.blank?
        return "Pídele al cliente el celular o el correo de #{name} (los que dio no son válidos o faltan)."
      end
      return "Recomendación registrada (prueba): #{name}" if @dry_run

      tenant = @contact.tenant
      existing = (phone && tenant.contacts.kept.find_by(phone_e164: phone)) ||
                 (email.present? && tenant.contacts.kept.find_by("lower(email) = ?", email))
      return "#{name} ya está en el CRM; un asesor le dará seguimiento. Agradécele al cliente." if existing

      owner = @contact.owner_user || tenant.ai_agent_config.default_owner
      first_name, last_name = name.split(" ", 2)
      referred = tenant.contacts.create!(
        first_name: first_name, last_name: last_name, company_name: args["empresa"].to_s.strip.presence,
        phone_e164: phone, email: email.presence, country: @contact.country, owner_user: owner,
        source_kind: "referral", source_label: "Referido por #{@contact.display_name}",
        referred_by_contact: @contact
      )
      opportunity = Contacts::ProspectOpportunityCreator.call(
        contact: referred, actor: owner, origin: "ai_agent_referral",
        lead_source: tenant.lead_sources.active.find_by(kind: "referral")
      )
      note = args["nota"].to_s.strip.truncate(300)
      opportunity&.update!(description: [ "Recomendado por #{@contact.display_name} (asistente IA).", note.presence ].compact.join(" "))
      "Recomendación registrada: #{referred.display_name}. Un asesor lo contactará; agradécele al cliente."
    end

    # Celular en E.164; un número local se interpreta en el país del cliente que recomienda.
    def referral_e164(raw)
      raw = raw.to_s.strip
      return nil if raw.blank?

      parsed = Phonelib.parse(raw, @contact.country.presence || "CO")
      parsed.valid? ? parsed.e164 : nil
    end

    # ---- Agenda --------------------------------------------------------------

    def availability(args)
      return "La agenda no está configurada." unless @scheduler

      from = (Date.parse(args["desde"].to_s) rescue nil)
      from = @scheduler.start_of_day(from) if from
      slots = @scheduler.available_slots(from: from)
      return "No hay horarios libres en los próximos días. Ofrece que un asesor confirme la reunión." if slots.empty?

      "Horarios libres (ofrece 2 o 3, no todos):\n" +
        slots.map { |s| "- #{@scheduler.label(s)} → inicio: #{s.iso8601}" }.join("\n")
    end

    def book(args)
      return "La agenda no está configurada." unless @scheduler
      return "Ya tiene una cita el #{@scheduler.label(upcoming.starts_at)}; usa reprogramar_cita si quiere cambiarla." if upcoming
      return "Cita agendada (prueba) para #{args['inicio']}" if @dry_run

      ensure_opportunity!
      appointment = @scheduler.book!(contact: @contact, opportunity: @opportunity, starts_at: args["inicio"],
                                     reason: args["motivo"])
      "Cita agendada: #{@scheduler.label(appointment.starts_at)}. Confírmale al cliente la fecha y hora."
    end

    def reschedule(args)
      return "La agenda no está configurada." unless @scheduler
      return "El cliente no tiene citas próximas." unless upcoming
      return "Cita reprogramada (prueba) para #{args['nuevo_inicio']}" if @dry_run

      appointment = @scheduler.reschedule!(upcoming, args["nuevo_inicio"])
      "Cita reprogramada: #{@scheduler.label(appointment.starts_at)}."
    end

    def cancel
      return "La agenda no está configurada." unless @scheduler
      return "El cliente no tiene citas próximas." unless upcoming
      return "Cita cancelada (prueba)" if @dry_run

      @scheduler.cancel!(upcoming)
      "Cita cancelada. Pregúntale si quiere agendar en otro momento."
    end

    def upcoming
      return nil if @contact.new_record?

      @upcoming ||= @contact.appointments.upcoming.first
    end

    # Un contacto nuevo de WhatsApp no tiene oportunidad: al calificarlo o
    # agendarle, el asistente la abre (pipeline por defecto, fuente WhatsApp) a
    # nombre del dueño del contacto o del «asesor por defecto» del asistente.
    def ensure_opportunity!
      return @opportunity if @opportunity

      tenant = @contact.tenant
      owner = @contact.owner_user || tenant.ai_agent_config.default_owner
      return nil unless owner

      # Llegó por un anuncio de Meta (Click-to-WhatsApp): fuente Meta.
      kinds = WhatsApp::AdReferral.latest_for(@contact) ? %w[meta whatsapp] : %w[whatsapp]
      source = kinds.lazy.filter_map { |k| tenant.lead_sources.active.find_by(kind: k) }.first
      @opportunity = Contacts::ProspectOpportunityCreator.call(contact: @contact, actor: owner, origin: "ai_agent",
                                                               lead_source: source)
      @opportunity ||= @contact.opportunities.kept.open.order(last_activity_at: :desc).first
    end

    def notify_hot_lead(summary)
      notify_team(
        kind: "ai_agent_hot_lead",
        title: "Lead caliente: #{@contact.display_name}",
        body: summary.to_s.truncate(200).presence || "El asistente IA lo calificó como caliente."
      )
    end

    # Al dueño (oportunidad o contacto); si no hay, a admin y manager.
    def notify_team(kind:, title:, body:)
      owner = @opportunity&.owner_user || @contact.owner_user
      users = owner ? [ owner ] : @contact.tenant.users.where(role: %w[admin manager]).to_a
      users.each do |user|
        Notification.create!(tenant: @contact.tenant, user: user, kind: kind, title: title, body: body,
                             resource: @contact)
      end
    end
  end
end
