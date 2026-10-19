# frozen_string_literal: true

# ============================================================================
# Rack::Attack — rate limiting y protección de endpoints (A.6.8 ISO 27001)
# Caché: Solid Cache (prod/dev) o memory en test — sin Redis.
# ============================================================================

class Rack::Attack
  Rack::Attack.cache.store =
    if Rails.env.test?
      ActiveSupport::Cache::MemoryStore.new
    elsif Rails.env.development?
      # Evita depender de solid_cache_entries al arrancar (Rack::Attack no necesita persistencia en dev).
      ActiveSupport::Cache::MemoryStore.new
    else
      Rails.cache
    end

  # IP del visitante. Detrás de CloudFront `req.ip` es la del edge; con
  # TRUST_CLOUDFRONT_VIEWER_IP=true se usa `CloudFront-Viewer-Address` (ver config/initializers/viewer_ip.rb).
  # Sin la variable, o sin el header, cae a `req.ip` (comportamiento anterior).
  def self.client_ip(req)
    ViewerIpMiddleware.viewer_ip(req.env) || req.ip
  end

  safelist("allow-localhost") { |req| req.ip == "127.0.0.1" || req.ip == "::1" }

  # Webhooks firmados por el proveedor: SES (firma de SNS + tema SES_SNS_TOPIC_ARN) y
  # WhatsApp Cloud (X-Hub-Signature-256). Un envío masivo genera cientos de avisos por
  # minuto (entregas, aperturas, estados) desde pocas IPs de AWS/Meta: con el límite
  # general de 60/min se respondía 429 y se perdían rebotes y quejas. Cada aviso se valida
  # por firma; aquí solo queda un techo alto contra inundaciones.
  SIGNED_WEBHOOK_PATHS = %w[/api/v1/webhooks/ses /api/v1/webhooks/whatsapp/cloud].freeze

  def self.signed_webhook?(req)
    req.post? && SIGNED_WEBHOOK_PATHS.include?(req.path)
  end

  throttle("webhooks/ip", limit: 60, period: 1.minute) do |req|
    client_ip(req) if req.path.start_with?("/api/v1/webhooks/") && !signed_webhook?(req)
  end

  throttle("webhooks/signed/ip", limit: 6000, period: 1.minute) do |req|
    client_ip(req) if signed_webhook?(req)
  end

  throttle("auth/ip", limit: 10, period: 1.minute) do |req|
    next unless req.post?

    client_ip(req) if req.path == "/api/v1/sessions" ||
                      req.path == "/api/v1/sessions/refresh" ||
                      req.path.start_with?("/api/v1/password/")
  end

  throttle("auth/email", limit: 5, period: 1.minute) do |req|
    if req.path == "/api/v1/sessions" && req.post?
      req.params["user"]&.dig("email").to_s.downcase.strip.presence
    end
  end

  throttle("public/landings", limit: 200, period: 1.minute) do |req|
    client_ip(req) if req.path.start_with?("/api/v1/public/")
  end

  throttle("integrations/ip", limit: 30, period: 1.minute) do |req|
    client_ip(req) if req.path.start_with?("/api/v1/integrations/")
  end

  self.throttled_responder = lambda do |env|
    retry_after = (env["rack.attack.match_data"] || {})[:period]
    [
      429,
      {
        "Content-Type"  => "application/json",
        "Retry-After"   => retry_after.to_s
      },
      [ { error: "too_many_requests", message: "Demasiadas solicitudes. Intenta en #{retry_after}s." }.to_json ]
    ]
  end
end
