# frozen_string_literal: true

# ============================================================================
# AppointmentMailer — correos al CLIENTE sobre su cita (fase 3 del asistente IA)
# ============================================================================
#   reminder — recordatorio antes de la cita
#   no_show  — «no pudimos conectarnos, ¿reagendamos?»
#   staff_invitation — al ASESOR: invitación .ics (agendar / reprogramar / cancelar)
# Sale desde el dominio verificado del tenant (EmailMarketing::Sender) si existe;
# si no, desde el remitente por defecto del CRM.
#
# daily_summary — resumen de citas del día para admin / manager.
# ============================================================================
class AppointmentMailer < ApplicationMailer
  def reminder
    prepare
    mail(to: @contact.email, subject: "Recordatorio: tu reunión con #{@tenant.name} — #{@when}", **sender)
  end

  def no_show
    prepare
    mail(to: @contact.email, subject: "¿Reagendamos tu reunión con #{@tenant.name}?", **sender)
  end

  # Al ASESOR: invitación de calendario (.ics) al agendar, reprogramar (REQUEST)
  # o cancelar (CANCEL). Ver AiAgent::CalendarInvite.
  def staff_invitation
    prepare
    @owner = @appointment.owner_user
    @method = params[:method] || "REQUEST"
    @canceled = @method == "CANCEL"
    from = default_from
    ics = AiAgent::CalendarInvite.call(
      @appointment, method: @method, organizer: Mail::Address.new(from).address,
                    summary: "Reunión #{@tenant.name} – #{@contact.display_name}",
                    description: staff_description, location: @location
    )
    attachments["invitacion.ics"] = { mime_type: "text/calendar; method=#{@method}; charset=UTF-8", content: ics }
    subject = @canceled ? "Cancelada: reunión con #{@contact.display_name}" : "Reunión con #{@contact.display_name} — #{@when}"
    mail(to: @owner.email, from: from, subject: subject)
  end

  def daily_summary
    @tenant = params[:tenant]
    @user = params[:user]
    @rows = params[:rows]
    mail(to: @user.email, subject: "Citas de hoy en #{@tenant.name} (#{@rows.size})")
  end

  private

  def prepare
    @appointment = params[:appointment]
    @tenant = params[:tenant] || @appointment.tenant
    @contact = @appointment.contact
    scheduler = AiAgent::Scheduler.new(@tenant)
    @when = scheduler.label(@appointment.starts_at)
    @location = @tenant.ai_agent_config.calendar["location"].presence
    @name = @contact.kind_company? ? @contact.company_name : @contact.first_name
    @name = nil if @name == Contacts::Merger::WHATSAPP_PLACEHOLDER
  end

  def staff_description
    [
      "Agendada por el asistente IA del CRM.",
      ("Motivo: #{@appointment.notes}" if @appointment.notes.present?),
      "Cliente: #{@contact.display_name}",
      ("Empresa: #{@contact.company_name}" if @contact.company_name.present?),
      ("Celular: #{@contact.phone_e164_safe}" if @contact.phone_e164_safe.present?),
      ("Correo: #{@contact.email}" if @contact.email.present?)
    ].compact.join("\n")
  end

  def sender
    email_sender = @tenant.email_sender
    return {} unless email_sender.verified?

    { from: email_sender.from_header, reply_to: email_sender.reply_to }.compact
  end
end
