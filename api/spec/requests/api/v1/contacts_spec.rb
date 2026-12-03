# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Contacts", type: :request do
  let(:tenant)  { ActsAsTenant.current_tenant }
  let(:manager) { create(:user, :manager, tenant: tenant) }
  let(:consultant) { create(:user, :consultant, tenant: tenant) }

  describe "autenticación y tenant" do
    it "401 si no hay JWT" do
      get "/api/v1/contacts", headers: tenant_headers(tenant)
      expect(response).to have_http_status(:unauthorized)
    end

    it "400 si no resuelve tenant" do
      get "/api/v1/contacts", headers: { "Authorization" => "Bearer #{jwt_for(manager)}" }
      expect(response).to have_http_status(:bad_request)
      expect(json["error"]).to eq("tenant_missing")
    end

    it "403 si el JWT corresponde a otro tenant (tenant_mismatch)", :without_tenant do
      home_tenant = create(:tenant, slug: "home")
      other_tenant = create(:tenant, slug: "other")
      user = ActsAsTenant.with_tenant(home_tenant) { create(:user, :manager, tenant: home_tenant) }

      get "/api/v1/contacts",
          headers: {
            "Authorization" => "Bearer #{jwt_for(user)}",
            "X-Tenant-Slug" => other_tenant.slug
          }
      expect(response).to have_http_status(:forbidden)
      expect(json["error"]).to eq("tenant_mismatch")
    end
  end

  describe "GET /api/v1/contacts/stats" do
    let!(:won_contact) do
      c = create(:contact, tenant: tenant, owner_user: manager, first_name: "Cliente")
      pipe = create(:pipeline_with_stages, tenant: tenant)
      won_stage = pipe.pipeline_stages.find_by(closed_won: true)
      create(:opportunity, tenant: tenant, contact: c, owner_user: manager,
             pipeline: pipe, pipeline_stage: won_stage, status: "won")
      c
    end

    let!(:prospect_contact) do
      c = create(:contact, tenant: tenant, owner_user: manager, first_name: "Prospecto")
      pipe = create(:pipeline_with_stages, tenant: tenant)
      create(:opportunity, tenant: tenant, contact: c, owner_user: manager,
             pipeline: pipe, pipeline_stage: pipe.pipeline_stages.first, status: "new_lead")
      c
    end

    it "devuelve conteos por segmento" do
      get "/api/v1/contacts/stats", headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "clients")).to be >= 1
      expect(json.dig("data", "prospects")).to be >= 1
      expect(json).to include("data" => hash_including("hot_leads", "stale", "stale_days"))
    end
  end

  describe "GET /api/v1/contacts" do
    let!(:contact_a) { create(:contact, tenant: tenant, first_name: "Ana") }
    # Apellido y correo fijos: con los de Faker («Santana», «juliana@…») la búsqueda
    # ?q=Ana también traía a Beto y el spec fallaba al azar (CI #201).
    let!(:contact_b) do
      create(:contact, tenant: tenant, first_name: "Beto", last_name: "Pérez", email: "beto.perez@example.com")
    end

    it "200 con lista paginada JSON:API" do
      get "/api/v1/contacts", headers: auth_headers(manager)

      expect(response).to have_http_status(:ok)
      ids = json["data"].map { |d| d["id"].to_i }
      expect(ids).to match_array([contact_a.id, contact_b.id])
      expect(json.dig("meta", "pagination")).to include("page", "pages", "count")
    end

    it "filtra por ?q=" do
      get "/api/v1/contacts?q=Ana", headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      ids = json["data"].map { |d| d["id"].to_i }
      expect(ids).to eq([contact_a.id])
    end

    it "filtra por kind=company" do
      company = create(:contact, :company, tenant: tenant)
      get "/api/v1/contacts?kind=company", headers: auth_headers(manager)
      ids = json["data"].map { |d| d["id"].to_i }
      expect(ids).to include(company.id)
      expect(ids).not_to include(contact_a.id, contact_b.id)
    end

    it "filtra por segment=clients (contactos con opp ganada)" do
      pipe = create(:pipeline_with_stages, tenant: tenant)
      won_stage = pipe.pipeline_stages.find_by(closed_won: true)
      client = create(:contact, tenant: tenant, owner_user: manager, first_name: "SoloCliente")
      create(:opportunity, tenant: tenant, contact: client, owner_user: manager,
             pipeline: pipe, pipeline_stage: won_stage, status: "won")
      bare = create(:contact, tenant: tenant, first_name: "SinOpp")

      get "/api/v1/contacts?segment=clients", headers: auth_headers(manager)
      ids = json["data"].map { |d| d["id"].to_i }
      expect(ids).to include(client.id)
      expect(ids).not_to include(bare.id)
    end

    describe "filtro por oportunidades (opportunity_status / pipeline_stage_id)" do
      let(:viewer) { create(:user, :viewer, tenant: tenant) }
      let(:pipe) { create(:pipeline_with_stages, tenant: tenant) }
      let(:discovery) { pipe.pipeline_stages.find_by(name: "Discovery") }
      let(:proposal)  { pipe.pipeline_stages.find_by(name: "Proposal") }
      let(:won_stage) { pipe.pipeline_stages.find_by(closed_won: true) }

      def opp_for(contact, stage:, status: "new_lead", owner: manager)
        create(:opportunity, tenant: tenant, contact: contact, owner_user: owner,
               pipeline: pipe, pipeline_stage: stage, status: status)
      end

      let!(:open_contact) { create(:contact, tenant: tenant, first_name: "Abierta").tap { |c| opp_for(c, stage: proposal) } }
      let!(:won_contact)  { create(:contact, tenant: tenant, first_name: "Ganada").tap { |c| opp_for(c, stage: won_stage, status: "won") } }
      let!(:lost_contact) { create(:contact, tenant: tenant, first_name: "Perdida").tap { |c| opp_for(c, stage: discovery, status: "lost") } }

      def ids_for(query, user: manager)
        get "/api/v1/contacts?#{query}", headers: auth_headers(user)
        expect(response).to have_http_status(:ok)
        json["data"].map { |d| d["id"].to_i }
      end

      it "open = con al menos una oportunidad abierta" do
        expect(ids_for("opportunity_status=open")).to eq([ open_contact.id ])
      end

      it "won = con oportunidad ganada" do
        expect(ids_for("opportunity_status=won")).to eq([ won_contact.id ])
      end

      it "lost = con oportunidad perdida" do
        expect(ids_for("opportunity_status=lost")).to eq([ lost_contact.id ])
      end

      it "none = sin oportunidades (ignora descartadas y fusionadas)" do
        discarded = create(:contact, tenant: tenant, first_name: "Descartada")
        opp_for(discarded, stage: discovery).discard
        merged = create(:contact, tenant: tenant, first_name: "Fusionada")
        opp_for(merged, stage: discovery, status: "merged")

        expect(ids_for("opportunity_status=none"))
          .to match_array([ contact_a.id, contact_b.id, discarded.id, merged.id ])
      end

      it "pipeline_stage_id = con oportunidad en esa etapa" do
        expect(ids_for("pipeline_stage_id=#{proposal.id}")).to eq([ open_contact.id ])
        expect(ids_for("pipeline_stage_id=#{discovery.id}")).to eq([ lost_contact.id ])
      end

      it "combina estado y etapa" do
        expect(ids_for("opportunity_status=open&pipeline_stage_id=#{discovery.id}")).to be_empty
      end

      it "ignora estados desconocidos" do
        expect(ids_for("opportunity_status=x").size).to eq(5)
      end

      it "viewer también puede filtrar" do
        expect(ids_for("opportunity_status=won", user: viewer)).to eq([ won_contact.id ])
      end

      it "consultor: solo cuenta sus oportunidades" do
        mine = create(:contact, tenant: tenant, owner_user: consultant, first_name: "Mia")
        opp_for(mine, stage: proposal, owner: consultant)
        # Contacto sin dueño (visible) con oportunidad abierta de otro usuario.
        shared = create(:contact, tenant: tenant, first_name: "Compartido")
        opp_for(shared, stage: proposal)

        open_ids = ids_for("opportunity_status=open", user: consultant)
        expect(open_ids).to include(mine.id)
        expect(open_ids).not_to include(shared.id, open_contact.id)

        stage_ids = ids_for("pipeline_stage_id=#{proposal.id}", user: consultant)
        expect(stage_ids).to eq([ mine.id ])
      end
    end

    describe "filtro whatsapp_consent" do
      let!(:confirmed) do
        create(:contact, tenant: tenant, first_name: "Confirmo").tap { |c| c.mark_whatsapp_opt_in!(source: "reply_confirm") }
      end
      let!(:declined) do
        create(:contact, tenant: tenant, first_name: "Nego").tap { |c| c.mark_whatsapp_opt_out!(source: "reply") }
      end
      let!(:imported) do
        create(:contact, tenant: tenant, first_name: "Importado").tap { |c| c.mark_whatsapp_opt_in!(source: "import") }
      end

      def ids_for(value)
        get "/api/v1/contacts?whatsapp_consent=#{value}", headers: auth_headers(manager)
        expect(response).to have_http_status(:ok)
        json["data"].map { |d| d["id"].to_i }
      end

      it "confirmed = solo quienes respondieron Sí" do
        expect(ids_for("confirmed")).to eq([ confirmed.id ])
      end

      it "opted_out = solo quienes dijeron No" do
        expect(ids_for("opted_out")).to eq([ declined.id ])
      end

      it "unconfirmed = con opt-in pero sin confirmar Sí" do
        expect(ids_for("unconfirmed")).to eq([ imported.id ])
      end

      it "none = sin opt-in ni opt-out" do
        expect(ids_for("none")).to match_array([ contact_a.id, contact_b.id ])
      end

      it "ignora valores desconocidos" do
        expect(ids_for("x").size).to eq(5)
      end

      it "respeta el scope del consultor" do
        mine = create(:contact, tenant: tenant, owner_user: consultant, first_name: "Mio")
        mine.mark_whatsapp_opt_in!(source: "reply_confirm")
        create(:contact, tenant: tenant, owner_user: manager).mark_whatsapp_opt_in!(source: "reply_confirm")

        get "/api/v1/contacts?whatsapp_consent=confirmed", headers: auth_headers(consultant)
        ids = json["data"].map { |d| d["id"].to_i }
        expect(ids).to include(mine.id)
        expect(ids.size).to eq(2) # el propio + el sin dueño (bandeja sin asignar)
      end
    end

    it "consultant ve sus contactos y los sin dueño (bandeja sin asignar), no los de otro consultor" do
      own = create(:contact, tenant: tenant, owner_user: consultant)
      other_owner = create(:user, :consultant, tenant: tenant)
      foreign = create(:contact, tenant: tenant, owner_user: other_owner)

      get "/api/v1/contacts", headers: auth_headers(consultant)
      ids = json["data"].map { |d| d["id"].to_i }
      expect(ids).to include(own.id, contact_a.id, contact_b.id) # contact_a/b sin owner_user (RFC §6.6, bandeja compartida)
      expect(ids).not_to include(foreign.id)
    end

    it "expone can_edit según ContactPolicy#update?" do
      pipe = create(:pipeline_with_stages, tenant: tenant)
      shared = create(:contact, tenant: tenant, owner_user: manager)
      create(:opportunity, tenant: tenant, contact: shared, owner_user: consultant,
             pipeline: pipe, pipeline_stage: pipe.pipeline_stages.first)
      other_owner = create(:user, :consultant, tenant: tenant)
      foreign = create(:contact, tenant: tenant, owner_user: other_owner)

      get "/api/v1/contacts", headers: auth_headers(consultant)
      row = json["data"].find { |d| d["id"].to_i == shared.id }
      expect(row.dig("attributes", "can_edit")).to be(true)

      # Sin dueño: visible (bandeja compartida) pero no editable hasta reclamarlo.
      unassigned_row = json["data"].find { |d| d["id"].to_i == contact_a.id }
      expect(unassigned_row.dig("attributes", "can_edit")).to be(false)

      foreign_row = json["data"].find { |d| d["id"].to_i == foreign.id }
      expect(foreign_row).to be_nil
    end
  end

  describe "POST /api/v1/contacts" do
    it "201 y crea con owner=current_user y oportunidad prospecto en pipeline" do
      pipe = create(:pipeline_with_stages, tenant: tenant, is_default: true)
      create(:lead_source, tenant: tenant, kind: "manual")
      payload = { contact: { kind: "person", first_name: "Nuevo", last_name: "Prospect", email: "np@iswo.co" } }.to_json

      expect {
        post "/api/v1/contacts", params: payload, headers: auth_headers(consultant)
      }.to change(Contact, :count).by(1)
        .and change(Opportunity, :count).by(1)

      expect(response).to have_http_status(:created)
      created = Contact.last
      expect(created.owner_user_id).to eq(consultant.id)
      expect(json.dig("data", "attributes", "first_name")).to eq("Nuevo")

      opp = Opportunity.order(:id).last
      expect(opp.contact_id).to eq(created.id)
      expect(opp.owner_user_id).to eq(consultant.id)
      expect(opp.pipeline_id).to eq(pipe.id)
      expect(opp.status).to eq("new_lead")

      get "/api/v1/opportunities", headers: auth_headers(manager)
      opp_ids = json["data"].map { |d| d["id"].to_i }
      expect(opp_ids).to include(opp.id)
    end

    it "422 con detalles de validación si falta nombre y company" do
      payload = { contact: { kind: "person" } }.to_json
      post "/api/v1/contacts", params: payload, headers: auth_headers(manager)

      expect(response).to have_http_status(:unprocessable_content).or have_http_status(:unprocessable_entity)
      expect(json["error"]).to eq("unprocessable_entity")
      expect(json["details"]).to be_present
    end
  end

  describe "PATCH /api/v1/contacts/:id" do
    let(:other_consultant) { create(:user, :consultant, tenant: tenant) }
    let!(:contact) { create(:contact, tenant: tenant, owner_user: other_consultant) }

    it "manager puede actualizar cualquier contacto" do
      patch "/api/v1/contacts/#{contact.id}",
            params: { contact: { first_name: "Editado" } }.to_json,
            headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(contact.reload.first_name).to eq("Editado")
    end

    it "consultant ajeno no encuentra el contacto (404 vía policy_scope)" do
      patch "/api/v1/contacts/#{contact.id}",
            params: { contact: { first_name: "Hackeado" } }.to_json,
            headers: auth_headers(consultant)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/contacts/:id/claim" do
    let(:admin) { create(:user, :admin, tenant: tenant) }

    it "consultant reclama un contacto sin dueño (bandeja sin asignar)" do
      unowned = create(:contact, tenant: tenant)
      post "/api/v1/contacts/#{unowned.id}/claim", headers: auth_headers(consultant)
      expect(response).to have_http_status(:ok)
      expect(unowned.reload.owner_user_id).to eq(consultant.id)
    end

    it "404 si el contacto ya tiene dueño (invisible vía policy_scope para otro consultor)" do
      taken = create(:contact, tenant: tenant, owner_user: manager)
      post "/api/v1/contacts/#{taken.id}/claim", headers: auth_headers(consultant)
      expect(response).to have_http_status(:not_found)
      expect(taken.reload.owner_user_id).to eq(manager.id)
    end

    it "403 si un admin intenta reclamar un contacto que ya tiene dueño" do
      taken = create(:contact, tenant: tenant, owner_user: manager)
      post "/api/v1/contacts/#{taken.id}/claim", headers: auth_headers(admin)
      expect(response).to have_http_status(:forbidden)
      expect(taken.reload.owner_user_id).to eq(manager.id)
    end
  end

  describe "DELETE /api/v1/contacts/:id" do
    let!(:contact) { create(:contact, tenant: tenant) }

    it "admin hace soft-delete (discard) y responde 204" do
      admin = create(:user, :admin, tenant: tenant)
      delete "/api/v1/contacts/#{contact.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:no_content)
      expect(contact.reload.discarded?).to be(true)
    end

    it "manager no puede destruir (403)" do
      delete "/api/v1/contacts/#{contact.id}", headers: auth_headers(manager)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /api/v1/contacts/import_template" do
    it "devuelve plantilla Excel .xlsx (200)" do
      get "/api/v1/contacts/import_template", headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Type"]).to include("spreadsheet")
      expect(response.headers["Content-Disposition"]).to include("plantilla_contactos.xlsx")
      expect(response.body.bytesize).to be_positive
    end

    it "tiene las columnas de la plantilla en español y las hojas de ayuda" do
      require "roo"
      pipeline = create(:pipeline, tenant: tenant, is_default: true)
      create(:lead_source, tenant: tenant, name: "Feria ISO", kind: "manual")
      create(:pipeline_stage, tenant: tenant, pipeline: pipeline, name: "Calificada")

      get "/api/v1/contacts/import_template", headers: auth_headers(manager)

      file = Tempfile.new(["plantilla", ".xlsx"], binmode: true)
      file.write(response.body)
      file.rewind
      book = Roo::Excelx.new(file.path)
      expect(book.sheet("Contactos").row(1)).to eq(
        [ "Nombres", "Apellidos", "Cédula o NIT", "Cargo", "Celular (con indicativo)", "Correo", "Empresa",
          "País", "Ciudad", "Origen del lead", "Fecha de cierre", "Etapa", "Notas" ]
      )
      expect(book.sheets).to eq(%w[Contactos Instrucciones Fuentes Etapas])
      expect(book.sheet("Contactos").last_row).to eq(1) # sin filas vacías que el importador contaría
    ensure
      file&.close!
    end

    it "intercala los campos propios del tenant: los del contacto tras «Empresa», los del negocio tras «Ciudad»" do
      require "roo"
      create(:tenant_field_definition, tenant: tenant, entity: "contact", key: "linkedin", label: "LinkedIn", position: 1)
      create(:tenant_field_definition, tenant: tenant, entity: "opportunity", key: "normas", label: "Normas", position: 1)

      get "/api/v1/contacts/import_template", headers: auth_headers(manager)

      file = Tempfile.new([ "plantilla", ".xlsx" ], binmode: true)
      file.write(response.body)
      file.rewind
      row = Roo::Excelx.new(file.path).sheet("Contactos").row(1)
      expect(row[6..10]).to eq([ "Empresa", "LinkedIn", "País", "Ciudad", "Normas" ])
    ensure
      file&.close!
    end

    it "consultant puede descargar plantilla (create)" do
      get "/api/v1/contacts/import_template", headers: auth_headers(consultant)
      expect(response).to have_http_status(:ok)
    end
  end

  describe "POST /api/v1/contacts/import" do
    def csv_upload(email_local = nil)
      suffix = email_local || SecureRandom.hex(4)
      body = <<~CSV
        first_name,last_name,email,country
        Import,Test,import_test_#{suffix}@example.com,CO
      CSV
      tempfile = Tempfile.new(["contacts", ".csv"])
      tempfile.write(body)
      tempfile.rewind
      Rack::Test::UploadedFile.new(tempfile.path, "text/csv")
    end

    it "crea contactos desde CSV (200)" do
      post "/api/v1/contacts/import",
           params: { file: csv_upload },
           headers: auth_headers(manager)

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "created_count")).to eq(1)
      expect(json.dig("data", "errors")).to eq([])
    end

    it "crea contactos desde Excel .xlsx (200)" do
      require "caxlsx"

      tempfile = nil
      suffix = SecureRandom.hex(4)
      package = Axlsx::Package.new
      package.workbook.add_worksheet(name: "Contactos") do |sheet|
        sheet.add_row %w[first_name last_name email country]
        sheet.add_row ["Import", "Test", "import_xlsx_#{suffix}@example.com", "CO"]
      end
      tempfile = Tempfile.new(["contacts", ".xlsx"], binmode: true)
      package.serialize(tempfile.path)
      tempfile.rewind
      upload = Rack::Test::UploadedFile.new(
        tempfile.path,
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
      )

      post "/api/v1/contacts/import",
           params: { file: upload },
           headers: auth_headers(manager)

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "created_count")).to eq(1)
      expect(json.dig("data", "errors")).to eq([])
    ensure
      tempfile&.close!
    end

    it "viewer no puede importar (403)" do
      viewer = create(:user, :viewer, tenant: tenant)
      post "/api/v1/contacts/import",
           params: { file: csv_upload },
           headers: auth_headers(viewer)

      expect(response).to have_http_status(:forbidden)
    end

    it "aplica el mapeo de columnas enviado como JSON" do
      tempfile = Tempfile.new([ "base", ".csv" ])
      tempfile.write("Cliente,Código\nAna Ruiz,X-1\n")
      tempfile.rewind
      upload = Rack::Test::UploadedFile.new(tempfile.path, "text/csv")

      post "/api/v1/contacts/import",
           params: { file: upload, mapping: { "0" => "full_name", "1" => "ignore" }.to_json },
           headers: auth_headers(manager)

      expect(response).to have_http_status(:ok)
      c = ActsAsTenant.with_tenant(tenant) { Contact.order(:id).last }
      expect([ c.first_name, c.last_name, c.notes ]).to eq([ "Ana", "Ruiz", nil ])
    end
  end

  describe "POST /api/v1/contacts/import_preview" do
    def upload(content, ext = ".csv")
      tf = Tempfile.new([ "base", ext ])
      tf.write(content)
      tf.rewind
      Rack::Test::UploadedFile.new(tf.path, "text/csv", original_filename: "base#{ext}")
    end

    it "devuelve columnas, ejemplos y destino sugerido sin crear contactos" do
      expect {
        post "/api/v1/contacts/import_preview",
             params: { file: upload("Nombre;E-mail;Notas internas\nAna;ana@e.co;VIP\n") },
             headers: auth_headers(manager)
      }.not_to change(Contact, :count)

      expect(response).to have_http_status(:ok)
      cols = json.dig("data", "columns")
      expect(cols.map { |c| c["suggested"] }).to eq(%w[full_name email notes])
      expect(cols.first["samples"]).to eq([ "Ana" ])
      expect(json.dig("data", "total_rows")).to eq(1)
      expect(json.dig("data", "can_create_fields")).to be(false)
    end

    it "archivo no admitido → 422 con mensaje" do
      post "/api/v1/contacts/import_preview", params: { file: upload("x", ".pdf") }, headers: auth_headers(manager)

      expect(response).to have_http_status(:unprocessable_content)
      expect(json["message"]).to match(/Formato no admitido/)
    end

    it "viewer no puede (403)" do
      viewer = create(:user, :viewer, tenant: tenant)
      post "/api/v1/contacts/import_preview", params: { file: upload("Nombre\nAna\n") }, headers: auth_headers(viewer)

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "POST /api/v1/contacts/export" do
    it "manager encola ExportGenerationJob y devuelve 202" do
      expect(ExportGenerationJob).to receive(:perform_later)

      post "/api/v1/contacts/export",
           params: { export_format: "xlsx" }.to_json,
           headers: auth_headers(manager)

      expect(response).to have_http_status(:accepted)
      expect(json.dig("data", "attributes", "format")).to eq("xlsx")
    end

    it "acepta filters como objeto JSON (sin error 500)" do
      expect(ExportGenerationJob).to receive(:perform_later)

      post "/api/v1/contacts/export",
           params: { export_format: "xlsx", filters: { kind_eq: "person" } }.to_json,
           headers: auth_headers(manager)

      expect(response).to have_http_status(:accepted)
      expect(json.dig("data", "attributes", "format")).to eq("xlsx")
      expect(json.dig("data", "attributes", "filters")).to include("kind_eq" => "person")
    end

    it "usa xlsx por defecto si no se envía export_format (API default format=json no rompe el enum)" do
      expect(ExportGenerationJob).to receive(:perform_later)

      post "/api/v1/contacts/export",
           params: { filters: {} }.to_json,
           headers: auth_headers(manager)

      expect(response).to have_http_status(:accepted)
      expect(json.dig("data", "attributes", "format")).to eq("xlsx")
    end

    it "consultant no puede exportar (403)" do
      post "/api/v1/contacts/export",
           params: { export_format: "xlsx" }.to_json,
           headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /api/v1/contacts/export.csv (RFC §6.7)" do
    let!(:contact_row) { create(:contact, tenant: tenant) }

    it "manager descarga CSV directamente" do
      get "/api/v1/contacts/export.csv", headers: auth_headers(manager)

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("text/csv")
      expect(response.headers["Content-Disposition"]).to include("attachment")
      expect(response.body).to include("email").or include(contact_row.email.to_s)
      expect(AuditEvent.where(action: "export", tenant: tenant).count).to be >= 1
    end

    it "consultant no puede descargar (403)" do
      get "/api/v1/contacts/export.csv", headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "POST /api/v1/contacts/backfill_whatsapp_opt_in" do
    let(:admin) { create(:user, :admin, tenant: tenant) }

    it "dry_run cuenta sin persistir" do
      wrote_first = create(:contact, tenant: tenant)
      create(:whatsapp_message, :inbound, :cloud, tenant: tenant, contact: wrote_first)
      # El create dispara el opt-in automático; lo revertimos para simular
      # contactos que escribieron ANTES de que existiera ese callback.
      wrote_first.update_column(:whatsapp_opt_in_at, nil)

      post "/api/v1/contacts/backfill_whatsapp_opt_in?dry_run=true", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "count")).to eq(1)
      expect(wrote_first.reload.whatsapp_opted_in?).to be(false)
    end

    it "marca opt-in a quien ya escribió y no toca a quien nunca escribió" do
      wrote = create(:contact, tenant: tenant)
      create(:whatsapp_message, :inbound, :cloud, tenant: tenant, contact: wrote)
      wrote.update_column(:whatsapp_opt_in_at, nil)
      never_wrote = create(:contact, tenant: tenant)

      post "/api/v1/contacts/backfill_whatsapp_opt_in", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "count")).to eq(1)
      expect(wrote.reload.whatsapp_opted_in?).to be(true)
      expect(wrote.whatsapp_opt_in_source).to eq("reply_stop_in")
      expect(never_wrote.reload.whatsapp_opted_in?).to be(false)
    end

    it "manager no puede (403, solo admin)" do
      post "/api/v1/contacts/backfill_whatsapp_opt_in", headers: auth_headers(manager)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "POST /api/v1/contacts/bulk_whatsapp_opt_in" do
    let(:admin) { create(:user, :admin, tenant: tenant) }

    it "admin marca opt-in manual a los ids dados" do
      c1 = create(:contact, tenant: tenant)
      c2 = create(:contact, tenant: tenant)
      untouched = create(:contact, tenant: tenant)

      post "/api/v1/contacts/bulk_whatsapp_opt_in",
           params: { ids: [c1.id, c2.id] }.to_json,
           headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "marked")).to eq(2)
      expect(c1.reload.whatsapp_opted_in?).to be(true)
      expect(c1.whatsapp_opt_in_source).to eq("manual")
      expect(c2.reload.whatsapp_opted_in?).to be(true)
      expect(untouched.reload.whatsapp_opted_in?).to be(false)
    end

    it "no recuenta ni sobreescribe contactos ya opt-in" do
      already = create(:contact, tenant: tenant)
      already.mark_whatsapp_opt_in!(source: "reply_stop_in")

      post "/api/v1/contacts/bulk_whatsapp_opt_in",
           params: { ids: [already.id] }.to_json,
           headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "marked")).to eq(0)
      expect(already.reload.whatsapp_opt_in_source).to eq("reply_stop_in")
    end

    it "manager sí puede (a diferencia del backfill, que es solo admin)" do
      c1 = create(:contact, tenant: tenant)

      post "/api/v1/contacts/bulk_whatsapp_opt_in",
           params: { ids: [c1.id] }.to_json,
           headers: auth_headers(manager)

      expect(response).to have_http_status(:ok)
      expect(c1.reload.whatsapp_opted_in?).to be(true)
    end

    it "consultant no puede (403)" do
      c1 = create(:contact, tenant: tenant)

      post "/api/v1/contacts/bulk_whatsapp_opt_in",
           params: { ids: [c1.id] }.to_json,
           headers: auth_headers(consultant)

      expect(response).to have_http_status(:forbidden)
    end

    it "400 si no hay ids" do
      post "/api/v1/contacts/bulk_whatsapp_opt_in",
           params: { ids: [] }.to_json,
           headers: auth_headers(admin)

      expect(response).to have_http_status(:bad_request)
    end

    it "no reactiva a quien dijo que no (opt-out) y lo informa en skipped_opted_out" do
      said_no = create(:contact, tenant: tenant)
      said_no.mark_whatsapp_opt_out!(source: "reply")

      post "/api/v1/contacts/bulk_whatsapp_opt_in",
           params: { ids: [said_no.id] }.to_json,
           headers: auth_headers(admin)

      expect(json.dig("data", "marked")).to eq(0)
      expect(json.dig("data", "skipped_opted_out")).to eq(1)
      expect(said_no.reload.whatsapp_opted_out?).to be(true)
    end
  end

  describe "POST /api/v1/contacts/bulk_whatsapp_opt_out" do
    it "manager registra opt-out manual y quita el opt-in" do
      c1 = create(:contact, tenant: tenant)
      c1.mark_whatsapp_opt_in!(source: "import")

      post "/api/v1/contacts/bulk_whatsapp_opt_out",
           params: { ids: [c1.id] }.to_json,
           headers: auth_headers(manager)

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "marked")).to eq(1)
      c1.reload
      expect(c1.whatsapp_opted_out?).to be(true)
      expect(c1.whatsapp_opt_out_source).to eq("manual")
      expect(c1.whatsapp_opted_in?).to be(false)
    end

    it "consultant no puede (403)" do
      c1 = create(:contact, tenant: tenant)

      post "/api/v1/contacts/bulk_whatsapp_opt_out",
           params: { ids: [c1.id] }.to_json,
           headers: auth_headers(consultant)

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "bajas de correo manuales" do
    it "manager da de baja y solo deshace las bajas manuales (no las del enlace)" do
      manual = create(:contact, tenant: tenant, email: "m@example.com")
      by_link = create(:contact, tenant: tenant, email: "l@example.com",
                                 email_opt_out_at: Time.current, email_opt_out_source: "unsubscribe")

      post "/api/v1/contacts/bulk_email_opt_out", params: { ids: [ manual.id ] }.to_json, headers: auth_headers(manager)
      expect(json.dig("data", "marked")).to eq(1)
      expect(manual.reload).to have_attributes(email_opt_out_source: "manual")

      post "/api/v1/contacts/bulk_email_opt_in", params: { ids: [ manual.id, by_link.id ] }.to_json,
                                                 headers: auth_headers(manager)
      expect(json["data"]).to eq("marked" => 1, "skipped" => 1)
      expect(manual.reload.email_opted_out?).to be(false)
      expect(by_link.reload.email_opted_out?).to be(true)
    end

    it "consultant no puede (403)" do
      c1 = create(:contact, tenant: tenant)
      post "/api/v1/contacts/bulk_email_opt_out", params: { ids: [ c1.id ] }.to_json, headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /api/v1/contacts/origin_options" do
    it "lista los orígenes con su conteo (admin/manager) y 403 para consultor" do
      2.times { create(:contact, tenant: tenant, source_kind: "import", source_label: "Excel: expo.xlsx") }
      create(:contact, tenant: tenant, source_kind: "web", source_label: "Landing ISO")

      get "/api/v1/contacts/origin_options", headers: auth_headers(manager)
      expect(response).to have_http_status(:ok)
      expect(json["data"].first).to eq("label" => "Excel: expo.xlsx", "kind" => "import", "count" => 2)

      get "/api/v1/contacts/origin_options", headers: auth_headers(consultant)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "POST /api/v1/contacts/:id/erase_personal_data (Ley 1581)" do
    let(:erasable) { create(:contact, tenant: tenant, first_name: "Laura", email: "laura@acme.com") }

    it "admin suprime los datos, incluso de un contacto ya eliminado; manager no puede" do
      post "/api/v1/contacts/#{erasable.id}/erase_personal_data", headers: auth_headers(create(:user, :manager, tenant: tenant))
      expect(response).to have_http_status(:forbidden)

      erasable.discard
      post "/api/v1/contacts/#{erasable.id}/erase_personal_data", headers: auth_headers(create(:user, :admin, tenant: tenant))
      expect(response).to have_http_status(:ok)
      expect(Contact.unscoped.find(erasable.id)).to have_attributes(first_name: "Datos eliminados", email: nil)
    end
  end

  describe "POST /api/v1/contacts/merge" do
    let(:admin) { create(:user, :admin, tenant: tenant) }
    let(:pipe) { create(:pipeline_with_stages, tenant: tenant) }
    let!(:principal) do
      create(:contact, tenant: tenant, first_name: "Ana", last_name: "Ruiz", email: "ana@acme.com", phone_e164: nil)
    end
    let!(:copia1) do
      create(:contact, tenant: tenant, first_name: "Ana", last_name: "Ruiz", email: "ana.ruiz@gmail.com", phone_e164: nil)
    end
    let!(:copia2) { create(:contact, tenant: tenant, first_name: "Ana R.", phone_e164: "+573001234567") }

    def merge!(user, survivor_id:, ids:)
      post "/api/v1/contacts/merge", params: { survivor_id: survivor_id, ids: ids }.to_json,
                                     headers: auth_headers(user)
    end

    it "manager fusiona los seleccionados en el principal y conserva todo" do
      opp = create(:opportunity, :skip_bant_recalc, tenant: tenant, contact: copia1, pipeline: pipe,
                                                    pipeline_stage: pipe.pipeline_stages.first)

      merge!(manager, survivor_id: principal.id, ids: [ principal.id, copia1.id, copia2.id ])

      expect(response).to have_http_status(:ok)
      expect(json.dig("data", "id")).to eq(principal.id.to_s)
      expect(json.dig("data", "attributes", "phone_e164")).to eq("+573001234567")
      merged = json.dig("data", "attributes", "merged_data")
      expect(merged.map { |e| e["contact_id"] }).to contain_exactly(copia1.id, copia2.id)
      expect(merged.find { |e| e["contact_id"] == copia1.id }.dig("fields", "email")).to eq("ana.ruiz@gmail.com")
      expect(opp.reload.contact_id).to eq(principal.id)
      expect(copia1.reload).to be_discarded
      expect(copia2.reload).to be_discarded
      expect(AuditEvent.where(action: "contact.merge", entity_id: principal.id).count).to eq(2)
    end

    it "consultor y viewer no pueden fusionar" do
      viewer = create(:user, :viewer, tenant: tenant)
      [ consultant, viewer ].each do |user|
        merge!(user, survivor_id: principal.id, ids: [ copia1.id ])
        expect(response).to have_http_status(:forbidden)
      end
      expect(copia1.reload).to be_kept
    end

    it "pide al menos 2 contactos y como máximo 20" do
      merge!(admin, survivor_id: principal.id, ids: [ principal.id ])
      expect(response).to have_http_status(:bad_request)

      merge!(admin, survivor_id: principal.id, ids: (1..25).to_a)
      expect(response).to have_http_status(:bad_request)
    end

    it "no fusiona contactos de otra empresa ni ya eliminados (y no cambia nada)" do
      ajeno = ActsAsTenant.without_tenant { create(:contact, tenant: create(:tenant), first_name: "Ajeno") }
      merge!(admin, survivor_id: principal.id, ids: [ copia1.id, ajeno.id ])
      expect(response).to have_http_status(:not_found)

      copia2.discard
      merge!(admin, survivor_id: principal.id, ids: [ copia1.id, copia2.id ])
      expect(response).to have_http_status(:not_found)
      expect(copia1.reload).to be_kept
    end
  end
end
