# frozen_string_literal: true

module AiAgent
  # ==========================================================================
  # AiAgent::OfficeHours — horario de atención del equipo
  # ==========================================================================
  # Los mismos días y horas de la agenda (Ajustes → Asistente IA → Agenda:
  # work_days, start_time, end_time) en la zona horaria del tenant.
  # - open?: si el equipo atiende en ese momento.
  # - business_time_between: tiempo en horario de atención entre dos momentos
  #   (un paso a asesor del viernes 14:30 lleva 30 min el lunes a las 8:00).
  # - next_opening_phrase: «hoy desde las 8:00», «mañana desde las 8:00» o
  #   «el lunes desde las 8:00», para decirle al cliente cuándo le responden.
  # - reply_when: «pronto» en horario de atención; si no, next_opening_phrase.
  # ==========================================================================
  class OfficeHours
    DAYS = %w[domingo lunes martes miércoles jueves viernes sábado].freeze
    MAX_DAYS = 31 # tope de días que se recorren al contar o buscar la apertura

    def initialize(tenant)
      calendar = tenant.ai_agent_config.calendar
      @zone = ActiveSupport::TimeZone[tenant.timezone.presence || "America/Bogota"] || Time.zone
      @work_days = Array(calendar["work_days"]).map(&:to_i)
      @start_time = calendar["start_time"].to_s
      @end_time = calendar["end_time"].to_s
    end

    def open?(time = Time.current)
      window(time.in_time_zone(@zone).to_date)&.cover?(time) || false
    end

    # Segundos en horario de atención entre from y to.
    def business_time_between(from, to)
      return 0 if to <= from

      first = from.in_time_zone(@zone).to_date
      last = [ to.in_time_zone(@zone).to_date, first + MAX_DAYS ].min
      (first..last).sum do |date|
        range = window(date)
        next 0 unless range

        overlap_start = [ range.begin, from ].max
        overlap_end = [ range.end, to ].min
        overlap_end > overlap_start ? (overlap_end - overlap_start) : 0
      end
    end

    # Inicio del próximo horario de atención (o nil si no hay días configurados).
    def next_opening(time = Time.current)
      today = time.in_time_zone(@zone).to_date
      (today..(today + MAX_DAYS)).each do |date|
        range = window(date)
        return range.begin if range && range.begin > time
      end
      nil
    end

    # Cuándo le responde una persona: «pronto» en horario; si no, la apertura.
    def reply_when(time = Time.current) = open?(time) ? "pronto" : next_opening_phrase(time)

    def next_opening_phrase(time = Time.current)
      opening = next_opening(time)
      return "en nuestro próximo horario de atención" unless opening

      local = time.in_time_zone(@zone).to_date
      day = case (opening.to_date - local).to_i
      when 0 then "hoy"
      when 1 then "mañana"
      else "el #{DAYS[opening.wday]}"
      end
      "#{day} desde las #{opening.strftime('%-H:%M')}"
    end

    private

    def window(date)
      return nil unless @work_days.include?(date.wday)

      open_at = @zone.parse("#{date} #{@start_time}")
      close_at = @zone.parse("#{date} #{@end_time}")
      return nil unless open_at && close_at && close_at > open_at

      open_at...close_at
    end
  end
end
