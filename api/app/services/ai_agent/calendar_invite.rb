# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::CalendarInvite — invitación de calendario (.ics) para el asesor
  # ==========================================================================
  # Una cuenta de servicio de Google no puede invitar participantes a un evento
  # (Google exige delegación de dominio), así que el CRM le manda al asesor la
  # invitación por correo (AppointmentMailer#staff_invitation). Gmail y Outlook
  # la muestran con «Sí / No / Quizás» y la agregan a su calendario.
  #
  # Mismo UID en agendar, reprogramar y cancelar: el calendario del asesor
  # actualiza o borra el mismo evento. SEQUENCE crece en cada envío.
  # ==========================================================================
  class CalendarInvite
    METHODS = %w[REQUEST CANCEL].freeze

    def self.call(...) = new(...).to_s

    # @param organizer [String] correo del remitente (el que envía la invitación)
    def initialize(appointment, method:, organizer:, summary:, description:, location: nil, sequence: Time.current.to_i)
      raise ArgumentError, "método inválido: #{method}" unless METHODS.include?(method)

      @appointment = appointment
      @method      = method
      @organizer   = organizer
      @summary     = summary
      @description = description
      @location    = location
      @sequence    = sequence
    end

    def to_s
      owner = @appointment.owner_user
      lines = [
        "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//ISWO CRM//Asistente IA//ES", "CALSCALE:GREGORIAN",
        "METHOD:#{@method}",
        "BEGIN:VEVENT",
        "UID:#{self.class.uid(@appointment)}",
        "SEQUENCE:#{@sequence}",
        "DTSTAMP:#{utc(Time.current)}",
        "DTSTART:#{utc(@appointment.starts_at)}",
        "DTEND:#{utc(@appointment.ends_at)}",
        "SUMMARY:#{escape(@summary)}",
        "DESCRIPTION:#{escape(@description)}",
        ("LOCATION:#{escape(@location)}" if @location.present?),
        "ORGANIZER;CN=#{param(@appointment.tenant.name)}:mailto:#{@organizer}",
        "ATTENDEE;CN=#{param(owner.name)};ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE:mailto:#{owner.email}",
        "STATUS:#{@method == 'CANCEL' ? 'CANCELLED' : 'CONFIRMED'}",
        "END:VEVENT", "END:VCALENDAR"
      ].compact
      lines.map { |line| fold(line) }.join("\r\n") + "\r\n"
    end

    def self.uid(appointment) = "appointment-#{appointment.id}@#{ENV.fetch('APP_HOST', 'iswocrm.com')}"

    private

    def utc(time) = time.utc.strftime("%Y%m%dT%H%M%SZ")

    # Texto (RFC 5545 §3.3.11): \ ; , y saltos de línea escapados.
    def escape(text)
      text.to_s.gsub(/\r?\n|[\\;,]/) { |c| c.start_with?("\r", "\n") ? "\\n" : "\\#{c}" }
    end

    # Parámetro (CN=…): entre comillas si trae caracteres especiales; sin comillas internas.
    def param(text)
      value = text.to_s.delete('"')
      value.match?(/[;:,]/) ? "\"#{value}\"" : value
    end

    # Líneas de máximo 75 octetos; la continuación empieza con un espacio.
    def fold(line)
      return line if line.bytesize <= 75

      parts = []
      current = +""
      line.each_char do |char|
        limit = parts.empty? ? 75 : 74
        if (current + char).bytesize > limit
          parts << current
          current = +""
        end
        current << char
      end
      parts << current
      parts.join("\r\n ")
    end
  end
end
