# frozen_string_literal: true

require "rails_helper"

RSpec.describe Rack::Attack do
  def request(path, method: "POST", ip: "54.240.197.1")
    Rack::Attack::Request.new(Rack::MockRequest.env_for(path, method: method, "REMOTE_ADDR" => ip))
  end

  def discriminator(name, req)
    described_class.throttles.fetch(name).block.call(req)
  end

  it "los webhooks firmados (SES, WhatsApp Cloud) no entran en el límite general de 60/min" do
    %w[/api/v1/webhooks/ses /api/v1/webhooks/whatsapp/cloud].each do |path|
      expect(discriminator("webhooks/ip", request(path))).to be_nil, path
      expect(discriminator("webhooks/signed/ip", request(path))).to eq("54.240.197.1"), path
    end
    expect(described_class.throttles.fetch("webhooks/signed/ip").limit).to be >= 6000
  end

  it "el resto de webhooks, y la verificación GET de WhatsApp, siguen con el límite general" do
    [ request("/api/v1/webhooks/meta"), request("/api/v1/webhooks/google"),
      request("/api/v1/webhooks/whatsapp/cloud", method: "GET") ].each do |req|
      expect(discriminator("webhooks/ip", req)).to eq("54.240.197.1"), req.path
      expect(discriminator("webhooks/signed/ip", req)).to be_nil, req.path
    end
  end
end
