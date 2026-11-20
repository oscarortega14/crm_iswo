# frozen_string_literal: true

require "rails_helper"

RSpec.describe Exports::FileBuilder do
  let(:tenant)  { ActsAsTenant.current_tenant }
  let(:contact) { create(:contact, tenant: tenant, first_name: "Ana", last_name: "Torres") }
  let(:scope)   { ActsAsTenant.with_tenant(tenant) { Contact.where(id: contact.id) } }

  after do
    Dir[Rails.root.join("tmp", "exports", "sync", "*.{csv,xlsx}")].each { |f| File.delete(f) if File.exist?(f) }
  end

  describe ".build (CSV)" do
    it "genera un archivo CSV con la fila del contacto" do
      result = described_class.build(scope: scope, resource: "contacts", format: "csv")
      expect(File.exist?(result.path)).to be(true)
      expect(result.row_count).to eq(1)
      expect(result.filename).to end_with(".csv")
      content = File.read(result.path)
      expect(content).to include("Ana")
    end

    it "genera CSV vacío (solo cabeceras) si el scope está vacío" do
      result = described_class.build(scope: Contact.none, resource: "contacts", format: "csv")
      expect(result.row_count).to eq(0)
      expect(File.exist?(result.path)).to be(true)
    end
  end

  describe ".build (XLSX)" do
    it "genera un archivo XLSX" do
      result = described_class.build(scope: scope, resource: "contacts", format: "xlsx")
      expect(File.exist?(result.path)).to be(true)
      expect(result.row_count).to eq(1)
      expect(result.filename).to end_with(".xlsx")
    end
  end

  describe "formato inválido" do
    it "lanza ArgumentError" do
      expect {
        described_class.build(scope: scope, resource: "contacts", format: "pdf")
      }.to raise_error(ArgumentError, /Formato no soportado/)
    end
  end

  describe "columnas legibles con origen del lead" do
    it "contactos: cabeceras en español, documento y celular legibles, origen desde la fuente del lead" do
      ActsAsTenant.with_tenant(tenant) do
        source = create(:lead_source, tenant: tenant, name: "Feria ISO", kind: "manual")
        company = create(:contact, tenant: tenant, kind: "company", company_name: "Andina S.A.S.",
                                   document_id: "900123456-7", phone_e164: "+576014567890", email: "c@andina.co")
        create(:opportunity, tenant: tenant, contact: company, lead_source: source)

        result = described_class.build(scope: Contact.where(id: company.id), resource: "contacts", format: "csv")
        rows = CSV.parse(File.read(result.path).delete_prefix("\uFEFF"), headers: true)

        expect(rows.headers).to eq(
          [ "Nombres", "Apellidos", "Cédula o NIT", "Cargo", "Celular (con indicativo)", "Correo", "Empresa",
            "País", "Ciudad", "Origen del lead", "Fecha de cierre", "Etapa", "Notas",
            "Tipo", "Historial de orígenes", "Creado" ]
        )
        expect(rows.headers.join).not_to match(/ciphertext|bidx|tenant_id/)
        expect(rows.first.to_h).to include("Nombres" => nil, "Empresa" => "Andina S.A.S.", "Tipo" => "Empresa",
                                           "Cédula o NIT" => "900123456-7", "País" => "Colombia",
                                           "Celular (con indicativo)" => "+576014567890", "Origen del lead" => "Feria ISO")
      end
    end

    it "contactos: estructura de Frank con los campos propios intercalados y se reimporta sin perder datos" do
      ActsAsTenant.with_tenant(tenant) do
        create(:tenant_field_definition, tenant: tenant, entity: "contact", key: "linkedin", label: "LinkedIn", position: 1)
        create(:tenant_field_definition, tenant: tenant, entity: "opportunity", key: "empleados",
                                         label: "Número de empleados", field_type: "number", position: 2)
        create(:tenant_field_definition, tenant: tenant, entity: "opportunity", key: "ciudad",
                                         label: "Ciudad", position: 3) # choca con la columna fija: se omite
        person = create(:contact, tenant: tenant, first_name: "Mariana", last_name: "Gómez", job_title: "Gerente HSEQ",
                                  company_name: "Agro Prueba", email: "mariana@ejemplo.co", city: "Medellín",
                                  notes: "Llamar en la tarde", custom_fields: { "linkedin" => "linkedin.com/in/mariana" })
        create(:opportunity, tenant: tenant, contact: person, expected_close_on: Date.new(2026, 12, 15),
                             custom_fields: { "empleados" => 3000 })

        result = described_class.build(scope: Contact.where(id: person.id), resource: "contacts", format: "csv")
        csv = File.read(result.path).delete_prefix("﻿")
        rows = CSV.parse(csv, headers: true)

        expect(rows.headers.first(13)).to eq(
          [ "Nombres", "Apellidos", "Cédula o NIT", "Cargo", "Celular (con indicativo)", "Correo", "Empresa",
            "LinkedIn", "País", "Ciudad", "Número de empleados", "Origen del lead", "Fecha de cierre" ]
        )
        expect(rows.headers.count("Ciudad")).to eq(1)
        expect(rows.first.to_h).to include("Nombres" => "Mariana", "Cargo" => "Gerente HSEQ", "Empresa" => "Agro Prueba",
                                           "LinkedIn" => "linkedin.com/in/mariana", "Número de empleados" => "3000",
                                           "Fecha de cierre" => "2026-12-15", "Notas" => "Llamar en la tarde")

        admin = create(:user, :admin, tenant: tenant)
        preview = Contacts::SpreadsheetImporter.new(tenant: tenant, user: admin, io: StringIO.new(csv),
                                                    filename: "export.csv").preview
        suggested = preview[:columns].to_h { |c| [ c[:header], c[:suggested] ] }

        expect(suggested).to include("LinkedIn" => "contact:linkedin", "Número de empleados" => "opportunity:empleados",
                                     "Fecha de cierre" => "close_date", "Notas" => "notes", "Tipo" => "kind",
                                     "Historial de orígenes" => "ignore", "Creado" => "ignore")
        expect(suggested.except("Notas").values).not_to include("notes")
      end
    end

    it "oportunidades: incluye el origen del lead y la etapa" do
      ActsAsTenant.with_tenant(tenant) do
        source = create(:lead_source, tenant: tenant, name: "Landing ISO 9001", kind: "web")
        opp = create(:opportunity, tenant: tenant, contact: contact, lead_source: source)

        result = described_class.build(scope: Opportunity.where(id: opp.id), resource: "opportunities", format: "csv")
        row = CSV.parse(File.read(result.path).delete_prefix("\uFEFF"), headers: true).first

        expect(row["Origen del lead"]).to eq("Landing ISO 9001")
        expect(row["Tipo"]).to eq("Persona natural")
        expect(row["Etapa"]).to eq(opp.pipeline_stage.name)
      end
    end
  end
end
