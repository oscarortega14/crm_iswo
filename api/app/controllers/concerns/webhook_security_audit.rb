# frozen_string_literal: true

# ============================================================================
# WebhookSecurityAudit — un webhook rechazado por firma o clave inválida queda
# como evento de seguridad (RFC-001 v2 del asistente §14 y §16; ISO A.5.24 / A.8.16)
# ============================================================================
#   reject_webhook!(provider: "whatsapp_cloud", reason: "invalid_signature")
#
# - Responde 403 y deja `[SECURITY]` en el log del servidor, cada vez.
# - Guarda un AuditEvent global (tenant NULL: aún no se sabe de quién es):
#   action "security.webhook_rejected" con proveedor, motivo, IP, ruta y
#   tamaño del cuerpo. Nunca el cuerpo ni la firma recibida.
# - Máximo un AuditEvent por proveedor + IP cada 10 min, para que una ráfaga
#   no llene la tabla (el log sí registra cada rechazo).
# ============================================================================
module WebhookSecurityAudit
  extend ActiveSupport::Concern

  ACTION = "security.webhook_rejected"
  THROTTLE = 10.minutes

  private

  def reject_webhook!(provider:, reason:)
    Rails.logger.error("[SECURITY] webhook rechazado provider=#{provider} reason=#{reason} ip=#{request.remote_ip}")
    record_webhook_rejection(provider, reason)
    head :forbidden
  end

  def record_webhook_rejection(provider, reason)
    key = [ "webhook_rejected", provider, request.remote_ip ]
    return unless Rails.cache.write(key, true, expires_in: THROTTLE, unless_exist: true)

    AuditLogger.record!(
      tenant: nil, user: nil, action: ACTION, entity_type: "Webhook",
      metadata: { provider: provider, reason: reason, path: request.path, bytes: request.content_length.to_i },
      ip_address: request.remote_ip, user_agent: request.user_agent
    )
  rescue StandardError => e
    Rails.logger.warn("[WebhookSecurityAudit] #{e.class}: #{e.message}")
  end
end
