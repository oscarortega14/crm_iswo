# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261019120000_remove_openwa_configuration")

RSpec.describe RemoveOpenwaConfiguration do
  let(:tenant) { ActsAsTenant.current_tenant }

  it "borra la configuración de OpenWA y conserva los mensajes y el resto de la configuración" do
    openwa = create(:ad_integration, :cloud, tenant: tenant, account_identifier: "sesion-1")
    openwa.update_columns(provider: "openwa")
    cloud = create(:ad_integration, :cloud, tenant: tenant, account_identifier: "+5731999999999")
    tenant.update_columns(settings: tenant.settings.merge(
      "whatsapp" => { "provider" => "openwa", "openwa_url" => "https://wa.test", "openwa_api_key" => "k",
                      "openwa_session_id" => "s", "number" => "+5731999999999" },
      "ai_agent" => { "enabled" => true }
    ))
    other = create(:tenant, settings: { "whatsapp" => { "provider" => "whatsapp_cloud" } })
    old_message = create(:whatsapp_message, :inbound, :openwa, tenant: tenant, body: "hola de antes")

    ActiveRecord::Migration.suppress_messages do
      ActiveRecord::Base.transaction { described_class.new.up }
    end

    ActsAsTenant.without_tenant do
      expect(AdIntegration.unscoped.where(id: openwa.id)).not_to exist
      expect(AdIntegration.unscoped.where(id: cloud.id)).to exist
    end
    expect(tenant.reload.settings["whatsapp"]).to eq("number" => "+5731999999999")
    expect(tenant.settings["ai_agent"]).to eq("enabled" => true)
    expect(other.reload.settings["whatsapp"]).to eq("provider" => "whatsapp_cloud")
    expect(old_message.reload).to have_attributes(provider: "openwa", body: "hola de antes")
  end
end
