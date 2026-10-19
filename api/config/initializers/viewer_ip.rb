# frozen_string_literal: true

require "ipaddr"

# IP real del visitante detrás de CloudFront + nginx (Dokku).
#
# Con CloudFront delante, `request.remote_ip` y `req.ip` (Rack::Attack) pasan a ser la
# IP del edge de CloudFront: Dokku/nginx fija `X-Forwarded-For` con su propio
# `$remote_addr`. Resultado: la auditoría guarda IPs del edge y los throttles por IP
# (`auth/ip`, `webhooks/ip`, ...) los compartirían todos los usuarios de un mismo edge.
#
# CloudFront entrega la IP real en `CloudFront-Viewer-Address` ("ip:puerto") cuando la
# origin request policy la reenvía (`AllViewerAndCloudFrontHeaders-2022-06`).
#
# Solo se aplica con `TRUST_CLOUDFRONT_VIEWER_IP=true`. Ese header es fiable únicamente si
# el tráfico llega por CloudFront: mientras el origen acepte conexiones directas, quien
# las haga puede falsearlo y saltarse los throttles. Encender la variable DESPUÉS de
# cambiar el DNS y, idealmente, de cerrar el security group del EC2 al prefix list de
# CloudFront (ver docs/07-seguridad/CLOUDFRONT_ORIGIN_LOCKDOWN.md en sig-web).
#
# Se inserta después de ActionDispatch::RemoteIp y reemplaza el valor que este calculó.
# Sin el header (o con uno inválido) no toca nada.
class ViewerIpMiddleware
  HEADER = "HTTP_CLOUDFRONT_VIEWER_ADDRESS"

  def initialize(app)
    @app = app
  end

  def call(env)
    ip = self.class.viewer_ip(env)
    env["action_dispatch.remote_ip"] = ip if ip
    @app.call(env)
  end

  def self.enabled?
    ENV["TRUST_CLOUDFRONT_VIEWER_IP"] == "true"
  end

  # IP del visitante según CloudFront, o nil si está apagado o el header falta/es inválido.
  def self.viewer_ip(env)
    return nil unless enabled?

    parse(env[HEADER])
  end

  # "203.0.113.7:51234" | "[2001:db8::1]:51234" | "2001:db8::1:51234" -> IP sin puerto, o nil.
  def self.parse(value)
    raw = value.to_s.strip
    return nil if raw.blank?

    host = if raw.start_with?("[")
             raw[/\A\[([^\]]+)\]/, 1]
    elsif raw.count(":") == 1
             raw.split(":").first
    else
             raw.sub(/:\d+\z/, "") # IPv6 sin corchetes: el último segmento es el puerto
    end
    IPAddr.new(host).to_s
  rescue IPAddr::Error
    nil
  end
end

Rails.application.config.middleware.insert_after ActionDispatch::RemoteIp, ViewerIpMiddleware
