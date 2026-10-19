# frozen_string_literal: true

require "rails_helper"

RSpec.describe ViewerIpMiddleware do
  def with_flag(value)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("TRUST_CLOUDFRONT_VIEWER_IP").and_return(value)
  end

  describe ".parse" do
    it "extrae la IP sin puerto en IPv4 e IPv6 (con y sin corchetes)" do
      expect(described_class.parse("203.0.113.7:51234")).to eq("203.0.113.7")
      expect(described_class.parse("[2001:db8::1]:51234")).to eq("2001:db8::1")
      expect(described_class.parse("2001:db8::1:51234")).to eq("2001:db8::1")
      expect(described_class.parse(" 203.0.113.7 ")).to eq("203.0.113.7")
    end

    it "rechaza valores inválidos" do
      [ "", nil, "basura", "999.1.1.1:80", "<script>", "1.2.3.4.5:80", "a:b:c" ].each do |value|
        expect(described_class.parse(value)).to be_nil, "debió rechazar #{value.inspect}"
      end
    end
  end

  describe "#call" do
    let(:seen) { [] }
    let(:app) { ->(env) { seen << env["action_dispatch.remote_ip"]; [ 200, {}, [ "ok" ] ] } }
    let(:env) do
      Rack::MockRequest.env_for("/", "action_dispatch.remote_ip" => "130.176.0.1",
                                     "HTTP_CLOUDFRONT_VIEWER_ADDRESS" => "203.0.113.7:51234")
    end

    it "reemplaza remote_ip cuando TRUST_CLOUDFRONT_VIEWER_IP=true y el header es válido" do
      with_flag("true")
      described_class.new(app).call(env)
      expect(seen.last).to eq("203.0.113.7")
    end

    it "no hace nada con la variable apagada, aunque llegue el header (anti-spoofing)" do
      with_flag(nil)
      described_class.new(app).call(env)
      expect(seen.last).to eq("130.176.0.1")
    end

    it "no hace nada si el header falta o es inválido" do
      with_flag("true")
      described_class.new(app).call(Rack::MockRequest.env_for("/", "action_dispatch.remote_ip" => "130.176.0.1"))
      expect(seen.last).to eq("130.176.0.1")
      bad = Rack::MockRequest.env_for("/", "action_dispatch.remote_ip" => "130.176.0.1",
                                           "HTTP_CLOUDFRONT_VIEWER_ADDRESS" => "basura")
      described_class.new(app).call(bad)
      expect(seen.last).to eq("130.176.0.1")
    end
  end

  describe "Rack::Attack.client_ip" do
    let(:request) do
      Rack::Attack::Request.new(
        Rack::MockRequest.env_for("/api/v1/sessions", "REMOTE_ADDR" => "130.176.0.1",
                                                      "HTTP_CLOUDFRONT_VIEWER_ADDRESS" => "203.0.113.7:51234")
      )
    end

    it "usa la IP del visitante cuando está habilitado" do
      with_flag("true")
      expect(Rack::Attack.client_ip(request)).to eq("203.0.113.7")
    end

    it "usa req.ip cuando está apagado" do
      with_flag(nil)
      expect(Rack::Attack.client_ip(request)).to eq("130.176.0.1")
    end
  end

  it "está en el stack de middleware justo después de ActionDispatch::RemoteIp" do
    stack = Rails.application.middleware.map(&:name)
    expect(stack.index("ViewerIpMiddleware")).to eq(stack.index("ActionDispatch::RemoteIp") + 1)
  end
end
