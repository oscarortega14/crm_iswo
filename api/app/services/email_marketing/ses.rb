# frozen_string_literal: true

module EmailMarketing
  # Cliente SES v2 compartido (misma cuenta/credenciales que ActionMailer:
  # IAM role del servidor o AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY + AWS_REGION).
  # En tests se reemplaza con `EmailMarketing::Ses.client = Aws::SESV2::Client.new(stub_responses: true)`.
  module Ses
    module_function

    def client
      @client ||= Aws::SESV2::Client.new(region: ENV.fetch("AWS_REGION", "us-east-1"))
    end

    def client=(value)
      @client = value
    end

    # Configuration set de marketing: publica entregas, rebotes, quejas,
    # aperturas y clics al tema SNS que llama a /api/v1/webhooks/ses.
    def configuration_set
      ENV["SES_MARKETING_CONFIGURATION_SET"].presence
    end

    # Correos por segundo que permite la cuenta (SendQuota de SES; 1 en el
    # sandbox). Se consulta una vez por hora; SES_MAX_SEND_RATE lo fija a mano.
    def max_send_rate
      manual = ENV["SES_MAX_SEND_RATE"].to_f
      return manual if manual.positive?

      Rails.cache.fetch("email_marketing/ses_max_send_rate", expires_in: 1.hour) do
        rate = client.get_account.send_quota&.max_send_rate.to_f
        rate.positive? ? rate : nil
      end || 1.0
    rescue Aws::SESV2::Errors::ServiceError, Seahorse::Client::NetworkingError => e
      Rails.logger.warn("[EmailMarketing::Ses] no se pudo leer la cuota: #{e.message}")
      1.0
    end
  end
end
