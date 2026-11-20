# frozen_string_literal: true

module Contacts
  # Al crear un contacto manualmente, abre una oportunidad en el pipeline por defecto
  # (cada lead nuevo es un prospecto visible en Oportunidades para admin/manager).
  # `stage:` (importación con columna "etapa") la ubica directamente en esa etapa
  # del pipeline por defecto; si es de cierre, sincroniza status won/lost.
  class ProspectOpportunityCreator
    # `custom_fields:` y `expected_close_on:` vienen de la importación (campos de la oportunidad).
    def self.call(contact:, actor:, stage: nil, origin: "contact_create", lead_source: nil, custom_fields: nil,
                  expected_close_on: nil)
      new(contact: contact, actor: actor, stage: stage, origin: origin, lead_source: lead_source,
          custom_fields: custom_fields, expected_close_on: expected_close_on).call
    end

    def initialize(contact:, actor:, stage: nil, origin: "contact_create", lead_source: nil, custom_fields: nil,
                   expected_close_on: nil)
      @contact = contact
      @actor   = actor
      @tenant  = contact.tenant
      @stage   = stage
      @origin  = origin
      @lead_source = lead_source
      @custom_fields = custom_fields.presence
      @expected_close_on = expected_close_on
    end

    def call
      return nil unless @contact.kept?
      return nil if @tenant.opportunities.kept.open.where(contact_id: @contact.id).exists?

      pipeline = @tenant.pipelines.find_by(is_default: true) || @tenant.pipelines.first
      stage    = (@stage if @stage && pipeline && @stage.pipeline_id == pipeline.id) ||
                 pipeline&.pipeline_stages&.order(:position)&.first
      unless pipeline && stage
        Rails.logger.warn("[ProspectOpportunityCreator] Sin pipeline/etapa en tenant #{@tenant.id}")
        return nil
      end

      owner  = @contact.owner_user || @actor
      source = @lead_source || @tenant.lead_sources.find_by(kind: "manual") || @tenant.lead_sources.first

      opp = @tenant.opportunities.create!(
        contact:          @contact,
        pipeline:         pipeline,
        pipeline_stage:   stage,
        owner_user:       owner,
        lead_source:      source,
        status:           status_for(stage),
        title:            default_title,
        currency:         @tenant.currency,
        last_activity_at: Time.current,
        **{ custom_fields: @custom_fields, expected_close_on: @expected_close_on }.compact
      )

      opp.opportunity_logs.create!(
        tenant:       @tenant,
        user:         @actor,
        action:       "create",
        changes_data: { origin: @origin, contact_id: @contact.id, stage: (stage.name if @stage) }.compact
      )

      Opportunities::DuplicateFlagsCreator.new(tenant: @tenant, actor: @actor).call(opp, @contact)
      notify_new_lead(opp)

      opp
    end

    private

    def status_for(stage)
      return "won"  if stage.closed_won?
      return "lost" if stage.closed_lost?

      "new_lead"
    end

    def default_title
      name = @contact.display_name.presence || "Sin nombre"
      "Prospecto — #{name}"
    end

    def notify_new_lead(opportunity)
      return unless defined?(Notifications::NewLeadNotifier)

      source = opportunity.lead_source
      Notifications::NewLeadNotifier.call(
        opportunity:  opportunity,
        actor:        @actor,
        source_kind:  source&.kind || "manual",
        source_label: source&.name
      )
    rescue NameError, ActiveRecord::RecordInvalid => e
      Rails.logger.warn("[Notification] new_lead contact=#{@contact.id}: #{e.message}")
    end
  end
end
