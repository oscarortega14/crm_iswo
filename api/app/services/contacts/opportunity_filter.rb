# frozen_string_literal: true

module Contacts
  # ==========================================================================
  # Contacts::OpportunityFilter — filtra contactos por sus oportunidades.
  # ==========================================================================
  # Usado por GET /api/v1/contacts (pantalla de contactos, filtro «Oportunidades»).
  #
  #   ?opportunity_status=open|won|lost|none
  #     open — al menos una oportunidad abierta
  #     won  — al menos una ganada
  #     lost — al menos una perdida
  #     none — ninguna oportunidad (visible para el usuario)
  #   ?pipeline_stage_id=<id> — al menos una oportunidad en esa etapa
  #
  # Solo cuenta oportunidades `kept` y no fusionadas, dentro del policy scope
  # del usuario (el consultor ve solo las suyas y las de su red), igual que
  # las tarjetas de Contacts::Stats.
  # ==========================================================================
  class OpportunityFilter
    STATUSES = %w[open won lost none].freeze

    def self.apply(scope, user:, status: nil, stage_id: nil)
      new(user).apply(scope, status: status, stage_id: stage_id)
    end

    def initialize(user)
      @user = user
    end

    def apply(scope, status:, stage_id:)
      scope = apply_status(scope, status.to_s) if STATUSES.include?(status.to_s)
      scope = apply_stage(scope, stage_id)     if stage_id.present?
      scope
    end

    private

    def opportunities
      @opportunities ||= OpportunityPolicy::Scope
                         .new(@user, Opportunity.kept)
                         .resolve
                         .where.not(status: "merged")
    end

    def apply_status(scope, status)
      case status
      when "open" then scope.where(id: opportunities.open.select(:contact_id))
      when "won"  then scope.where(id: opportunities.won.select(:contact_id))
      when "lost" then scope.where(id: opportunities.lost.select(:contact_id))
      when "none" then scope.where.not(id: opportunities.where.not(contact_id: nil).select(:contact_id))
      end
    end

    def apply_stage(scope, stage_id)
      scope.where(id: opportunities.where(pipeline_stage_id: stage_id.to_s).select(:contact_id))
    end
  end
end
