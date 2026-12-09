# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::Scheduler — agenda del asistente IA sobre Google Calendar
  # ==========================================================================
  # - available_slots: horarios libres según los días y horas de atención,
  #   la duración de la reunión, la anticipación mínima y lo ocupado en el
  #   Google Calendar (freeBusy) y en las citas del CRM.
  # - book!: vuelve a comprobar que el horario siga libre, crea el evento en
  #   Google y la cita (Appointment), mueve la oportunidad si alguna etapa
  #   tiene el disparador «se agendó una reunión» y avisa al asesor (campana,
  #   recordatorio e invitación de calendario por correo).
  # - cancel! / reschedule!: sobre la próxima cita del contacto.
  # ==========================================================================
  class Scheduler
    class Unavailable < StandardError; end

    SLOT_STEP = 30.minutes

    def initialize(tenant, calendar_client: nil)
      @tenant = tenant
      @config = tenant.ai_agent_config.calendar
      @zone   = ActiveSupport::TimeZone[tenant.timezone.presence || "America/Bogota"] || Time.zone
      @client = calendar_client
    end

    def duration = @config["duration_minutes"].to_i.minutes

    def start_of_day(date) = @zone.parse(date.to_s)

    # @return [Array<Time>] inicios libres (hora del tenant), máx. `limit`
    def available_slots(from: nil, limit: 8)
      earliest = [ Time.current + @config["min_notice_hours"].to_i.hours, from || Time.current ].max
      latest   = (@zone.now + @config["max_days_ahead"].to_i.days).end_of_day
      return [] if earliest >= latest

      busy = busy_ranges(earliest, latest)
      slots = []
      candidate_days(earliest, latest).each do |day|
        day_slots(day).each do |start|
          next if start < earliest
          next if busy.any? { |(b_start, b_end)| start < b_end && start + duration > b_start }

          slots << start
          return slots if slots.size >= limit
        end
      end
      slots
    end

    def book!(contact:, opportunity:, starts_at:, reason: nil)
      starts_at = @zone.parse(starts_at.to_s) unless starts_at.is_a?(Time)
      raise Unavailable, "Fecha u hora inválida." unless starts_at
      raise Unavailable, "Ese horario ya no está disponible." unless free?(starts_at)

      ends_at = starts_at + duration
      owner = opportunity&.owner_user || contact.owner_user
      event_id = client.create_event(
        summary: "Reunión #{@tenant.name} – #{contact.display_name}",
        description: event_description(contact, opportunity, reason, owner),
        starts_at: starts_at, ends_at: ends_at, time_zone: @zone.tzinfo.name, location: @config["location"]
      )
      appointment = create_appointment!(event_id, contact: contact, opportunity: opportunity, owner_user: owner,
                                                  starts_at: starts_at, ends_at: ends_at, title: "Reunión #{@tenant.name}",
                                                  notes: reason, google_event_id: event_id, source: "ai_agent",
                                                  booked_at: Time.current)
      after_booking(appointment)
      appointment
    end

    def reschedule!(appointment, starts_at)
      starts_at = @zone.parse(starts_at.to_s) unless starts_at.is_a?(Time)
      raise Unavailable, "Fecha u hora inválida." unless starts_at
      raise Unavailable, "Ese horario ya no está disponible." unless free?(starts_at, ignore: appointment)

      ends_at = starts_at + duration
      previous = { starts_at: appointment.starts_at, ends_at: appointment.ends_at }
      client.move_event(appointment.google_event_id, starts_at: starts_at, ends_at: ends_at,
                                                     time_zone: @zone.tzinfo.name) if appointment.google_event_id
      begin
        appointment.update!(starts_at: starts_at, ends_at: ends_at, confirmed_at: nil, client_reminders: {},
                            booked_at: Time.current)
      rescue StandardError
        # La cita no cambió en el CRM: el evento de Google vuelve a su horario.
        restore_event(appointment.google_event_id, **previous)
        raise
      end
      sync_staff_reminder!(appointment)
      notify(appointment, "Cita reprogramada: #{appointment.contact.display_name}")
      invite_owner(appointment, "REQUEST")
      appointment
    end

    def cancel!(appointment)
      client.delete_event(appointment.google_event_id) if appointment.google_event_id
      appointment.update!(status: "canceled", canceled_at: Time.current)
      appointment.staff_reminder&.update!(status: "done") if appointment.staff_reminder&.status_pending?
      notify(appointment, "Cita cancelada: #{appointment.contact.display_name}")
      invite_owner(appointment, "CANCEL")
      appointment
    end

    # «Probar conexión»: crea un evento de prueba y lo borra al instante, para
    # detectar un calendario compartido sin permiso para crear eventos antes de
    # que le pase a un cliente. Va a las 5:00 de dentro de 30 días, fuera de
    # horario, y sin invitaciones.
    def check_write_access!
      starts_at = @zone.parse("#{(@zone.today + 30)} 05:00")
      event_id = client.create_event(summary: "Prueba del CRM (se borra sola)",
                                     description: "Prueba de «Probar conexión» del asistente IA del CRM.",
                                     starts_at: starts_at, ends_at: starts_at + 15.minutes, time_zone: @zone.tzinfo.name)
      true
    ensure
      client.delete_event(event_id) if event_id
    end

    # Frase que termina en la hora: no agrega otro punto si ya termina en «a. m.».
    def self.sentence(text) = text.end_with?(".") ? text : "#{text}."

    # «jueves 2 de octubre, 10:00 a. m.»
    def label(time)
      t = time.in_time_zone(@zone)
      hour = t.strftime("%-I:%M")
      suffix = t.hour < 12 ? "a. m." : "p. m."
      "#{Responder::DAYS[t.wday]} #{t.day} de #{Responder::MONTHS[t.month - 1]}, #{hour} #{suffix}"
    end

    private

    def client
      @client ||= GoogleCalendar.new(@config["calendar_id"])
    end

    # Si la cita no se puede guardar, se borra el evento recién creado en
    # Google: si no, quedaría un evento sin cita ocupando la agenda.
    def create_appointment!(event_id, **attrs)
      @tenant.appointments.create!(**attrs)
    rescue StandardError
      begin
        client.delete_event(event_id)
      rescue GoogleCalendar::Error => e
        Rails.logger.warn("[AiAgent::Scheduler] no se pudo borrar el evento #{event_id}: #{e.message}")
      end
      raise
    end

    def restore_event(event_id, starts_at:, ends_at:)
      return unless event_id

      client.move_event(event_id, starts_at: starts_at, ends_at: ends_at, time_zone: @zone.tzinfo.name)
    rescue GoogleCalendar::Error => e
      Rails.logger.warn("[AiAgent::Scheduler] no se pudo devolver el evento #{event_id}: #{e.message}")
    end

    def free?(starts_at, ignore: nil)
      return false if starts_at < Time.current + @config["min_notice_hours"].to_i.hours
      return false unless day_slots(starts_at.in_time_zone(@zone).to_date).any? { |s| s == starts_at }

      busy_ranges(starts_at, starts_at + duration, ignore: ignore).none? do |(b_start, b_end)|
        starts_at < b_end && starts_at + duration > b_start
      end
    end

    def busy_ranges(from, to, ignore: nil)
      crm = @tenant.appointments.overlapping(from, to)
      crm = crm.where.not(id: ignore.id) if ignore
      google = client.busy(from, to)
      # El propio evento de la cita que se reprograma no cuenta como ocupado.
      if ignore
        google = google.reject { |(b_start, b_end)| b_start == ignore.starts_at && b_end == ignore.ends_at }
      end
      google + crm.pluck(:starts_at, :ends_at)
    end

    def candidate_days(from, to)
      (from.in_time_zone(@zone).to_date..to.in_time_zone(@zone).to_date).select do |d|
        @config["work_days"].include?(d.wday)
      end
    end

    def day_slots(date)
      return [] unless @config["work_days"].include?(date.wday)

      open_at  = @zone.parse("#{date} #{@config['start_time']}")
      close_at = @zone.parse("#{date} #{@config['end_time']}")
      slots = []
      t = open_at
      while t + duration <= close_at
        slots << t
        t += SLOT_STEP
      end
      slots
    end

    def event_description(contact, opportunity, reason, owner)
      [
        "Agendada por el asistente IA del CRM.",
        ("Motivo: #{reason}" if reason.present?),
        "Cliente: #{contact.display_name}",
        ("Empresa: #{contact.company_name}" if contact.company_name.present?),
        ("Celular: #{contact.phone_e164_safe}" if contact.phone_e164_safe.present?),
        ("Correo: #{contact.email}" if contact.email.present?),
        ("Asesor: #{owner.name}" if owner),
        ("Etapa: #{opportunity.pipeline_stage&.name}" if opportunity)
      ].compact.join("\n")
    end

    # Recordatorio al asesor (módulo Recordatorios) N minutos antes de la cita.
    def sync_staff_reminder!(appointment)
      minutes = @tenant.ai_agent_config.reminders["staff_offset_minutes"].to_i
      owner = appointment.owner_user
      return if minutes <= 0 || owner.nil? || appointment.opportunity.nil?
      return unless Reminders::StaffRecipient.eligible?(owner)

      remind_at = [ appointment.starts_at - minutes.minutes, Time.current + 1.minute ].max
      reminder = appointment.staff_reminder
      if reminder&.status_pending?
        reminder.update!(remind_at: remind_at, subject: staff_subject(appointment))
      else
        reminder = @tenant.reminders.create!(
          opportunity: appointment.opportunity, user: owner, remind_at: remind_at,
          channel: Reminders::StaffRecipient.phone_e164(owner) ? "whatsapp" : "in_app",
          subject: staff_subject(appointment), message: staff_message(appointment)
        )
        appointment.update_columns(staff_reminder_id: reminder.id)
      end
    end

    def staff_subject(appointment)
      "Reunión con #{appointment.contact.display_name} — #{label(appointment.starts_at)}"
    end

    def staff_message(appointment)
      contact = appointment.contact
      [ "Cita agendada por el asistente IA.", ("Motivo: #{appointment.notes}" if appointment.notes.present?),
        ("Empresa: #{contact.company_name}" if contact.company_name.present?),
        ("Celular: #{contact.phone_e164_safe}" if contact.phone_e164_safe.present?),
        ("Correo: #{contact.email}" if contact.email.present?) ].compact.join("\n")
    end

    def after_booking(appointment)
      if appointment.opportunity
        Opportunities::StageAutomation.call(opportunity: appointment.opportunity, trigger: "appointment_scheduled")
      end
      sync_staff_reminder!(appointment)
      notify(appointment, "Nueva cita: #{appointment.contact.display_name}")
      invite_owner(appointment, "REQUEST")
    end

    # Invitación de calendario por correo al asesor (AiAgent::CalendarInvite).
    # Si el calendario de la agenda es el del propio asesor, ya ve el evento.
    def invite_owner(appointment, method)
      owner = appointment.owner_user
      return if owner.nil? || owner.email.blank? || !(owner.active? && owner.kept?)
      return if owner.email.casecmp?(@config["calendar_id"].to_s.strip)

      AppointmentMailer.with(appointment: appointment, tenant: @tenant, method: method).staff_invitation.deliver_later
    rescue StandardError => e
      Rails.logger.warn("[AiAgent::Scheduler] invitación al asesor (cita #{appointment.id}): #{e.class}: #{e.message}")
    end

    def notify(appointment, title)
      users = appointment.owner_user ? [ appointment.owner_user ] : @tenant.users.where(role: %w[admin manager]).to_a
      body = "#{label(appointment.starts_at)}#{" · #{appointment.notes.truncate(120)}" if appointment.notes.present?}"
      users.each do |user|
        Notification.create!(tenant: @tenant, user: user, kind: "appointment", title: title, body: body,
                             resource: appointment.contact)
      end
    end
  end
end
