# frozen_string_literal: true

# Suite de conversaciones de referencia del asistente IA (AiAgent::Evaluation).
# Llama al modelo real (costo: unos centavos de dólar por corrida); no envía
# WhatsApp ni toca el CRM. Correr antes de cada despliegue que cambie el
# asistente o sus instrucciones.
#
#   bin/rails ai_agent:eval TENANT=iswo
#   bin/rails ai_agent:eval TENANT=iswo ONLY=pide_la_baja,objecion_caro REPEAT=3
#
# REPEAT corre cada caso varias veces (el modelo no siempre responde igual):
# un caso pasa solo si pasa todas las veces. Sale con código 1 si alguno falla.
namespace :ai_agent do
  desc "Conversaciones de referencia del asistente IA contra el modelo real (TENANT=slug)"
  task eval: :environment do
    slug = ENV.fetch("TENANT") { abort "Indica el tenant: TENANT=slug" }
    tenant = ActsAsTenant.without_tenant { Tenant.find_by(slug: slug) } or abort "No existe el tenant «#{slug}»."
    abort "Falta OPENAI_API_KEY." unless AiAgent::OpenaiClient.configured?
    abort "El tenant no tiene información del negocio en Ajustes → Asistente IA." if tenant.ai_agent_config.business_info.blank?

    only = ENV["ONLY"].to_s.split(",").map(&:strip).presence
    repeat = ENV.fetch("REPEAT", "1").to_i.clamp(1, 10)

    ActsAsTenant.with_tenant(tenant) do
      evaluation = AiAgent::Evaluation.new(tenant: tenant)
      runs = Array.new(repeat) { evaluation.run(only: only) }
      results = runs.flatten.group_by(&:name)

      puts "Asistente IA — conversaciones de referencia (#{tenant.slug}, modelo #{AiAgent::OpenaiClient.model_name}, " \
           "#{repeat} vez/veces cada una)\n\n"
      failed = 0
      results.each do |name, attempts|
        passed = attempts.count(&:passed)
        ok = passed == attempts.size
        failed += 1 unless ok
        puts "#{ok ? 'OK  ' : 'FALLA'} #{attempts.first.category.to_s.ljust(14)} #{name} (#{passed}/#{attempts.size})"
        attempts.reject(&:passed).each do |a|
          puts "        - #{a.failures.join('; ')}"
          puts "          respuesta: #{a.reply.to_s.squish.truncate(220)}"
          puts "          acciones: #{a.tools.join(', ').presence || 'ninguna'}"
        end
      end
      puts "\n#{results.size - failed}/#{results.size} casos OK"
      exit 1 if failed.positive?
    end
  end
end
