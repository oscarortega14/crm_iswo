# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmailMarketing::Ses do
  describe ".max_send_rate" do
    it "usa la cuota por segundo de la cuenta de SES" do
      ses_client.stub_responses(:get_account, { send_quota: { max_send_rate: 14.0 } })
      expect(described_class.max_send_rate).to eq(14.0)
    end

    it "SES_MAX_SEND_RATE la fija a mano sin consultar SES" do
      stub_const("ENV", ENV.to_h.merge("SES_MAX_SEND_RATE" => "5"))
      expect(described_class.max_send_rate).to eq(5.0)
      expect(ses_requests(:get_account)).to be_empty
    end

    it "si SES no responde, asume 1 por segundo (sandbox)" do
      ses_client.stub_responses(:get_account, "ServiceUnavailable")
      expect(described_class.max_send_rate).to eq(1.0)
    end
  end
end
