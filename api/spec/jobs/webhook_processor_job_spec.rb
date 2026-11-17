# frozen_string_literal: true

require "rails_helper"

RSpec.describe WebhookProcessorJob, type: :job do
  describe "whatsapp_cloud" do
    let(:tenant) { ActsAsTenant.current_tenant }
    let(:contact) { create(:contact, tenant: tenant) }

    it "actualiza estado saliente con statuses[] de Meta" do
      ActsAsTenant.with_tenant(tenant) do
        create(
          :ad_integration,
          :cloud,
          tenant: tenant,
          account_identifier: "109876543210"
        )
      end

      msg = create(
        :whatsapp_message,
        :cloud,
        tenant: tenant,
        contact: contact,
        direction: :out,
        provider_message_id: "wamid.STATUS123",
        status: "sent"
      )

      payload = {
        "entry" => [
          {
            "changes" => [
              {
                "value" => {
                  "metadata" => { "phone_number_id" => "109876543210" },
                  "statuses" => [
                    { "id" => "wamid.STATUS123", "status" => "delivered", "timestamp" => "1234567890" }
                  ]
                }
              }
            ]
          }
        ]
      }

      described_class.new.perform("whatsapp_cloud", payload)

      expect(msg.reload.status).to eq("delivered")
      expect(msg.delivered_at).to be_present
    end

    context "mensaje entrante", :without_tenant do
      def inbound_for(tenant, classified:)
        ActsAsTenant.with_tenant(tenant) do
          create(:ad_integration, :cloud, tenant: tenant, account_identifier: "555000111")
          contact = create(:contact, tenant: tenant, phone_e164: "+573001112222")
          pipeline = create(:pipeline_with_stages, tenant: tenant)
          opp = create(:opportunity, :skip_bant_recalc, tenant: tenant, contact: contact,
                                                        owner_user: create(:user, :consultant, tenant: tenant), pipeline: pipeline,
                                                        pipeline_stage: pipeline.pipeline_stages.first, temperature: "hot")
          if classified
            opp.opportunity_logs.create!(tenant: tenant, action: "classify",
                                         changes_data: { temperature: "hot", source: "ai_agent" })
          end
          opp
        end
      end

      def deliver_inbound
        payload = { "entry" => [ { "changes" => [ { "value" => {
          "metadata" => { "phone_number_id" => "555000111", "display_phone_number" => "573109998877" },
          "messages" => [ { "id" => "wamid.TEMP1", "from" => "573001112222", "type" => "text", "text" => { "body" => "Hola" } } ]
        } } ] } ] }
        described_class.new.perform("whatsapp_cloud", payload)
      end

      describe "anuncio de Meta (Click-to-WhatsApp)" do
        let(:referral) do
          { "source_url" => "https://fb.me/abc", "source_id" => "120211", "source_type" => "ad",
            "headline" => "Certifícate en ISO 9001", "body" => "Demo gratis", "ctwa_clid" => "ARAkLk" }
        end

        def deliver_from_ad(from)
          payload = { "entry" => [ { "changes" => [ { "value" => {
            "metadata" => { "phone_number_id" => "555000111", "display_phone_number" => "573109998877" },
            "contacts" => [ { "wa_id" => from, "profile" => { "name" => "Laura Gil" } } ],
            "messages" => [ { "id" => "wamid.AD#{from}", "from" => from, "type" => "text",
                              "text" => { "body" => "Hola, vi el anuncio" }, "referral" => referral } ]
          } } ] } ] }
          described_class.new.perform("whatsapp_cloud", payload)
        end

        it "un contacto nuevo queda con origen Meta y los datos del anuncio" do
          t = create(:tenant)
          ActsAsTenant.with_tenant(t) { create(:ad_integration, :cloud, tenant: t, account_identifier: "555000111") }

          deliver_from_ad("573005550001")

          ActsAsTenant.with_tenant(t) do
            c = t.contacts.find_by!(phone_e164: "+573005550001")
            expect(c).to have_attributes(source_kind: "meta", source_label: "Clic a WhatsApp: Certifícate en ISO 9001")
            expect(c.origins.sole).to include("kind" => "meta", "ad_id" => "120211", "ctwa_clid" => "ARAkLk",
                                              "headline" => "Certifícate en ISO 9001")
            expect(WhatsApp::AdReferral.latest_for(c).headline).to eq("Certifícate en ISO 9001")
          end
        end

        it "un contacto existente suma el anuncio a sus orígenes" do
          t = create(:tenant)
          c = ActsAsTenant.with_tenant(t) do
            create(:ad_integration, :cloud, tenant: t, account_identifier: "555000111")
            create(:contact, tenant: t, phone_e164: "+573005550002", source_kind: "import")
          end

          deliver_from_ad("573005550002")

          ActsAsTenant.with_tenant(t) do
            expect(c.reload.source_kind).to eq("import")
            expect(c.origins.map { |o| o["kind"] }).to eq(%w[import whatsapp meta])
          end
        end
      end

      it "un mensaje entrante no cambia la temperatura que puso el asistente" do
        tenant = create(:tenant)
        opp = inbound_for(tenant, classified: true)
        deliver_inbound
        ActsAsTenant.with_tenant(tenant) { expect(opp.reload.temperature).to eq("hot") }
      end

      it "sin calificación del asistente sigue recalculando por reglas" do
        tenant = create(:tenant)
        opp = inbound_for(tenant, classified: false)
        deliver_inbound
        ActsAsTenant.with_tenant(tenant) { expect(opp.reload.temperature).to eq("warm") }
      end

      it "persiste payload estilo Meta (text, contacts.profile, display_phone_number)" do
        t = create(:tenant)
        ActsAsTenant.with_tenant(t) do
          create(:ad_integration, :cloud, tenant: t, account_identifier: "7794189252778687")
        end

        wamid = "wamid.HBgLMTc4NjM1NTk5NjYVAGISEE"
        payload = {
          "object" => "whatsapp_business_account",
          "entry" => [
            {
              "id" => "215589313241560883",
              "changes" => [
                {
                  "field" => "messages",
                  "value" => {
                    "messaging_product" => "whatsapp",
                    "metadata" => {
                      "display_phone_number" => "15551797781",
                      "phone_number_id" => "7794189252778687"
                    },
                    "contacts" => [
                      {
                        "profile" => { "name" => "Jessica Laverdetman" },
                        "wa_id" => "17863559966"
                      }
                    ],
                    "messages" => [
                      {
                        "from" => "17863559966",
                        "id" => wamid,
                        "timestamp" => "1758254144",
                        "text" => { "body" => "Hi!" },
                        "type" => "text"
                      }
                    ]
                  }
                }
              ]
            }
          ]
        }

        described_class.new.perform("whatsapp_cloud", payload)

        ActsAsTenant.with_tenant(t) do
          inbound = WhatsappMessage.find_by(provider_message_id: wamid)
          expect(inbound).to be_present
          expect(inbound.body).to eq("Hi!")
          expect(inbound.direction).to eq("in")
          expect(inbound.to_number).to eq("+15551797781")
          expect(inbound.contact.first_name).to eq("Jessica")
          expect(inbound.contact.last_name).to eq("Laverdetman")
        end
      end

      it "guarda el texto que acompaña a una foto y el tipo de archivo; un audio llega sin texto" do
        t = create(:tenant)
        ActsAsTenant.with_tenant(t) { create(:ad_integration, :cloud, tenant: t, account_identifier: "7794189252778687") }
        messages = [
          { "from" => "17863559966", "id" => "wamid.img1", "timestamp" => "1758254144", "type" => "image",
            "image" => { "id" => "media-1", "caption" => "Este es el certificado" } },
          { "from" => "17863559966", "id" => "wamid.aud1", "timestamp" => "1758254145", "type" => "audio",
            "audio" => { "id" => "media-2", "voice" => true } }
        ]
        payload = { "entry" => [ { "changes" => [ { "value" => {
          "metadata" => { "display_phone_number" => "15551797781", "phone_number_id" => "7794189252778687" },
          "messages" => messages
        } } ] } ] }

        described_class.new.perform("whatsapp_cloud", payload)

        ActsAsTenant.with_tenant(t) do
          image = WhatsappMessage.find_by!(provider_message_id: "wamid.img1")
          audio = WhatsappMessage.find_by!(provider_message_id: "wamid.aud1")
          expect(image).to have_attributes(body: "Este es el certificado", inbound_media_kind: "image")
          expect(audio.body).to be_blank
          expect(audio.inbound_media_kind).to eq("audio")
        end
      end

      it "notifica al dueño del contacto si ya existe con owner_user" do
        t = create(:tenant)
        owner = ActsAsTenant.with_tenant(t) do
          create(:ad_integration, :cloud, tenant: t, account_identifier: "7794189252778687")
          u = create(:user, :consultant, tenant: t)
          create(:contact, tenant: t, owner_user: u, phone_e164: "+17863559966")
          u
        end

        payload = {
          "entry" => [ {
            "changes" => [ {
              "value" => {
                "metadata" => { "display_phone_number" => "15551797781", "phone_number_id" => "7794189252778687" },
                "contacts" => [ { "profile" => { "name" => "Jessica" }, "wa_id" => "17863559966" } ],
                "messages" => [ { "from" => "17863559966", "id" => "wamid.notif1",
                                  "timestamp" => "1758254144", "text" => { "body" => "Hola" }, "type" => "text" } ]
              }
            } ]
          } ]
        }

        described_class.new.perform("whatsapp_cloud", payload)

        notif = ActsAsTenant.with_tenant(t) { Notification.find_by(kind: "whatsapp_message_received") }
        expect(notif).to be_present
        expect(notif.user_id).to eq(owner.id)
      end

      it "si el contacto de ese número estaba eliminado, lo restaura y le cuelga el mensaje" do
        t = create(:tenant)
        deleted = ActsAsTenant.with_tenant(t) do
          create(:ad_integration, :cloud, tenant: t, account_identifier: "7794189252778687")
          c = create(:contact, tenant: t, first_name: "Lucio", phone_e164: "+17863559966")
          c.discard
          c
        end

        payload = {
          "entry" => [ {
            "changes" => [ {
              "value" => {
                "metadata" => { "display_phone_number" => "15551797781", "phone_number_id" => "7794189252778687" },
                "contacts" => [ { "profile" => { "name" => "Lucio P" }, "wa_id" => "17863559966" } ],
                "messages" => [ { "from" => "17863559966", "id" => "wamid.volvio1",
                                  "timestamp" => "1758254144", "text" => { "body" => "Hola otra vez" }, "type" => "text" } ]
              }
            } ]
          } ]
        }

        expect { described_class.new.perform("whatsapp_cloud", payload) }
          .not_to(change { ActsAsTenant.with_tenant(t) { Contact.with_discarded.count } })

        ActsAsTenant.with_tenant(t) do
          inbound = WhatsappMessage.find_by(provider_message_id: "wamid.volvio1")
          expect(inbound.contact_id).to eq(deleted.id)
          expect(deleted.reload).to be_kept
        end
      end
    end
  end
end
