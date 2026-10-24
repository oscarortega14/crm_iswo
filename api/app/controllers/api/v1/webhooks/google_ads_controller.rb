# frozen_string_literal: true

module Api
  module V1
    module Webhooks
      # ========================================================================
      # Webhooks::GoogleAdsController — Google Ads / Lead Form Extension
      # ========================================================================
      # Google manda POST con JSON. La autenticidad se valida con:
      #   - Header `Google-Adwords-Signature` (si está configurado), o
      #   - `key` query param contra GOOGLE_ADS_WEBHOOK_KEY.
      # ========================================================================
      class GoogleAdsController < BaseController
        include WebhookEnqueue
        include WebhookJsonPayload
        include WebhookSecurityAudit

        skip_before_action :authenticate_user!,            raise: false
        skip_before_action :verify_user_belongs_to_tenant, raise: false
        skip_before_action :resolve_tenant!,               raise: false
        skip_around_action :scope_to_tenant,               raise: false

        before_action :verify_key!

        # POST /api/v1/webhooks/google
        def create
          payload = parsed_webhook_payload
          return head :bad_request if payload == WebhookJsonPayload::INVALID_JSON_BODY

          enqueue_webhook_processor(
            "google",
            payload.merge("received_at" => Time.current.iso8601)
          )

          head :ok
        end

        private

        def verify_key!
          configured = ENV["GOOGLE_ADS_WEBHOOK_KEY"].to_s
          return reject_webhook!(provider: "google_ads", reason: "missing_secret") if configured.blank? && Rails.env.production?
          return if configured.blank?

          provided = params[:key].to_s
          return if ActiveSupport::SecurityUtils.secure_compare(configured, provided)

          reject_webhook!(provider: "google_ads", reason: provided.blank? ? "missing_key" : "invalid_key")
        end
      end
    end
  end
end
