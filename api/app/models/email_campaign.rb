# frozen_string_literal: true

# ============================================================================
# EmailCampaign — envío masivo de correo por AWS SES
# ============================================================================
# Sale del dominio propio del tenant (EmailMarketing::Sender, verificado en
# SES). Misma mecánica que WhatsappCampaign: al iniciar se congela la
# audiencia en email_campaign_recipients y EmailCampaignBatchJob despacha por
# lotes. Programada (scheduled_at futuro) → queda "scheduled" y el job la
# inicia a la hora indicada.
#
# Al iniciar, la campaña pasa a "running" con started_at vacío («preparando
# audiencia») y EmailCampaignStartJob congela la audiencia en segundo plano;
# el despacho espera a que started_at tenga fecha.
#
# Nunca se envía a quien se dio de baja, rebotó o marcó como spam
# (Contact#email_opted_out?) ni dos veces al mismo correo en una campaña.
# ============================================================================
class EmailCampaign < ApplicationRecord
  include TenantScoped

  STATUSES = %w[draft scheduled running paused completed canceled].freeze
  RESULT_KEYS = %w[pending sent delivered opened clicked bounced complained failed skipped unsubscribed].freeze

  belongs_to :tenant
  belongs_to :created_by_user, class_name: "User", optional: true
  has_many :email_campaign_recipients, dependent: :destroy

  enum :status, STATUSES.zip(STATUSES).to_h, prefix: :status, default: "draft"

  validates :name, presence: true
  validates :batch_size, numericality: { greater_than: 0, less_than_or_equal_to: 1000 }

  before_save :sanitize_body

  # Lanza ahora o programa (si scheduled_at es futuro).
  def launch!
    raise ArgumentError, "Solo se puede lanzar una campaña en borrador" unless status_draft?
    raise ArgumentError, not_launchable_reason if not_launchable_reason

    if scheduled_at.present? && scheduled_at > Time.current
      update!(status: "scheduled")
    else
      begin_start!
    end
  end

  # En curso, sin audiencia todavía: la congela EmailCampaignStartJob.
  def begin_start!
    update!(status: "running", started_at: nil)
    EmailCampaignStartJob.perform_later(id)
  end

  def audience_ready? = started_at.present?

  # Motivo por el que no se puede lanzar (nil = se puede).
  def not_launchable_reason
    sender = tenant.email_sender
    return "Falta verificar el dominio de envío en Email marketing → Remitente." unless sender.verified?
    return "Falta el asunto del correo." if subject.blank?
    return "El correo no tiene contenido." if body_html.blank?

    nil
  end

  # Congela la audiencia (lo corre EmailCampaignStartJob). Omite duplicados
  # por correo. Una sola vez: si ya se congeló, se canceló u otro job la está
  # congelando (advisory lock de la transacción), no hace nada.
  #
  # No bloquea la fila de la campaña mientras inserta: pausar o cancelar
  # desde la pantalla responde al instante. Si la cancelaron en medio, sus
  # destinatarios quedan omitidos al terminar.
  def start!
    transaction do
      key = self.class.connection.quote("email_campaign_start:#{id}")
      next unless self.class.connection.select_value("SELECT pg_try_advisory_xact_lock(hashtext(#{key}))")

      reload
      next if audience_ready? || !(status_running? || status_paused?)

      freeze_audience!
      update_columns(total_recipients: email_campaign_recipients.count, started_at: Time.current,
                     updated_at: Time.current)
    end
    skip_pending!("campaña cancelada") if reload.status_canceled?
  end

  def duplicate!(user)
    tenant.email_campaigns.create!(
      name: "#{name} (copia)", subject: subject, preheader: preheader, body_html: body_html,
      body_design: body_design, audience_filters: audience_filters, batch_size: batch_size,
      created_by_user: user
    )
  end

  # Conteo por resultado (ver EmailCampaignRecipient#result). Una consulta.
  def result_stats
    stats = RESULT_KEYS.index_with { 0 }
    email_campaign_recipients.pluck(:status, :opened_at, :clicked_at, :unsubscribed_at).each do |row|
      stats[EmailCampaignRecipient.result_for(*row)] += 1
    end
    stats.merge("total" => stats.values.sum)
  end

  def pause!  = update!(status: "paused")
  def resume! = update!(status: "running")

  def cancel!
    update!(status: "canceled")
    skip_pending!("campaña cancelada")
  end

  def skip_pending!(reason)
    email_campaign_recipients.status_pending.update_all(status: "skipped", skip_reason: reason)
  end

  private

  AUDIENCE_SLICE = 1_000

  # Inserta los destinatarios por bloques (sin instanciar contactos). El
  # primer contacto (menor id) gana cuando dos comparten correo.
  def freeze_audience!
    seen = Set.new
    EmailCampaigns::AudienceResolver.call(tenant: tenant, filters: audience_filters)
                                    .in_batches(of: AUDIENCE_SLICE) do |batch|
      rows = batch.pluck(:id, :email).filter_map do |contact_id, email|
        email = email.to_s.strip.downcase
        [ contact_id, email ] if email.present? && seen.add?(email)
      end
      next if rows.empty?

      opportunity_ids = latest_opportunity_ids(rows.map(&:first))
      now = Time.current
      email_campaign_recipients.insert_all!(rows.map do |contact_id, email|
        { tenant_id: tenant_id, contact_id: contact_id, email: email, status: "pending",
          opportunity_id: opportunity_ids[contact_id], created_at: now, updated_at: now }
      end)
    end
  end

  # contact_id → oportunidad con actividad más reciente (o la más nueva).
  def latest_opportunity_ids(contact_ids)
    tenant.opportunities.where(contact_id: contact_ids)
          .select("DISTINCT ON (opportunities.contact_id) opportunities.contact_id, opportunities.id")
          .order(Arel.sql("opportunities.contact_id, COALESCE(opportunities.last_activity_at, " \
                          "opportunities.created_at) DESC, opportunities.id"))
          .to_h { |o| [ o.contact_id, o.id ] }
  end

  def sanitize_body
    self.body_html = EmailMarketing::HtmlSanitizer.call(body_html) if will_save_change_to_body_html?
  end
end
