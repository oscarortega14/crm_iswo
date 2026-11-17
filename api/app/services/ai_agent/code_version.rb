# frozen_string_literal: true

module AiAgent
  # Huella del código del asistente (instrucciones fijas, herramientas y reglas
  # de app/services/ai_agent). Junto con AiAgentConfigVersion identifica con qué
  # prompt se generó cada respuesta (RFC-001 v2 del asistente §13), sin depender
  # de que el despliegue exponga el commit.
  module CodeVersion
    def self.current
      @current ||= begin
        files = Dir[File.join(__dir__, "*.rb")].sort
        Digest::SHA256.hexdigest(files.map { |f| File.read(f) }.join("\0"))[0, 12]
      end
    end
  end
end
