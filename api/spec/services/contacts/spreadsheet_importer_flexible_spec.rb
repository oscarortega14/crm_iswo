# frozen_string_literal: true

require "rails_helper"
require "tempfile"
require "caxlsx"

# Importación con la estructura que tenga cada empresa: vista previa, mapeo de
# columnas y formato uniforme en el CRM.
RSpec.describe Contacts::SpreadsheetImporter do
  let(:tenant) { ActsAsTenant.current_tenant }
  let(:admin)  { create(:user, :admin, tenant: tenant) }
  let(:consultant) { create(:user, :consultant, tenant: tenant) }

  def file_with(content, ext: ".csv", binary: false)
    tf = Tempfile.new([ "base", ext ], binmode: binary)
    tf.write(content)
    tf.rewind
    tf
  end

  def xlsx_with(sheets)
    package = Axlsx::Package.new
    sheets.each do |name, rows|
      package.workbook.add_worksheet(name: name) { |s| rows.each { |r| s.add_row(r) } }
    end
    tf = Tempfile.new([ "base", ".xlsx" ], binmode: true)
    package.serialize(tf.path)
    tf
  end

  def importer(io, filename:, user: admin, mapping: nil)
    described_class.new(tenant: tenant, user: user, io: io, filename: filename, mapping: mapping)
  end

  def contact(email)
    ActsAsTenant.with_tenant(tenant) { Contact.find_by(email: email) }
  end

  describe "lectura del archivo" do
    it "CSV separado por «;» y guardado en Windows-1252 (Excel en español)" do
      csv = "Nombre;Correo;Ciudad\nJosé Muñoz;jose@e.co;Medellín\n".encode("Windows-1252")
      result = importer(file_with(csv, binary: true), filename: "base.csv").call

      expect(result.created_count).to eq(1)
      expect(contact("jose@e.co")).to have_attributes(first_name: "José", last_name: "Muñoz", city: "Medellín")
    end

    it "Excel con títulos que no están en la primera fila y varias hojas (usa la de datos)" do
      io = xlsx_with(
        "Resumen" => [ [ "Reporte de clientes" ], [ "Total", 1 ] ],
        "Clientes" => [ [ "Base de clientes 2026" ], [], [ "Nombre completo", "E-mail", "Tel. celular" ],
                        [ "ANA MARÍA RUIZ PÉREZ", "Ana@E.co", "300 123 4567" ] ]
      )
      preview = importer(io, filename: "base.xlsx").preview
      expect(preview).to include(sheet_name: "Clientes", header_row: 3, total_rows: 1)

      result = importer(io, filename: "base.xlsx").call
      expect(result.errors).to be_empty
      expect(contact("ana@e.co")).to have_attributes(first_name: "Ana María", last_name: "Ruiz Pérez",
                                                     phone_e164: "+573001234567")
    end

    it "sin títulos: deduce las columnas por los valores" do
      csv = "Pedro Gómez,pedro@e.co,3001112233\nLuisa Mora,luisa@e.co,3104445566\n"
      preview = importer(file_with(csv), filename: "sin_titulos.csv").preview
      expect(preview[:columns].map { |c| c[:suggested] }).to eq(%w[full_name email phone])

      importer(file_with(csv), filename: "sin_titulos.csv").call
      expect(contact("luisa@e.co")).to have_attributes(first_name: "Luisa", phone_e164: "+573104445566")
    end

    it "formato no admitido → error claro" do
      result = importer(StringIO.new("x"), filename: "base.pdf").call
      expect(result.errors.first[:message]).to match(/Formato no admitido/)
    end
  end

  describe "vista previa" do
    it "reconoce títulos variados y lleva lo desconocido a Notas" do
      csv = "Nombre del cliente,Correo de la empresa,Teléfono fijo,Razón social,Fecha de compra\n" \
            "Ana Ruiz,ana@e.co,6014567890,Acme,2026-01-10\n"
      preview = importer(file_with(csv), filename: "base.csv").preview

      expect(preview[:columns].map { |c| [ c[:header], c[:suggested] ] }).to eq([
        [ "Nombre del cliente", "full_name" ], [ "Correo de la empresa", "email" ], [ "Teléfono fijo", "phone" ],
        [ "Razón social", "company" ], [ "Fecha de compra", "notes" ]
      ])
      expect(preview[:columns].first[:samples]).to eq([ "Ana Ruiz" ])
    end

    it "sugiere el campo personalizado con el mismo nombre y lo ofrece como destino" do
      create(:tenant_field_definition, tenant: tenant, entity: "contact", key: "sector", label: "Sector")
      preview = importer(file_with("Nombre,Sector\nAna,Salud\n"), filename: "b.csv").preview

      expect(preview[:columns].last[:suggested]).to eq("contact:sector")
      expect(preview[:targets]).to include(hash_including(value: "contact:sector", group: "Campos del contacto"))
    end

    it "solo el admin puede crear campos nuevos desde la importación" do
      io = file_with("Nombre\nAna\n")
      expect(importer(io, filename: "b.csv").preview[:can_create_fields]).to be(true)
      expect(importer(file_with("Nombre\nAna\n"), filename: "b.csv", user: consultant).preview[:targets].map { |t| t[:value] })
        .not_to include("new_field")
    end
  end

  describe "importación con mapeo" do
    let(:csv) do
      "Cliente,Mail,ID interno,Sector,Presupuesto,Vendedor\n" \
      "maría del carmen lópez,maria@e.co,A-17,salud,\"$ 1.200.000\",Carlos\n"
    end

    it "aplica el destino elegido para cada columna, convierte tipos e ignora lo marcado" do
      pipeline = create(:pipeline, tenant: tenant, is_default: true)
      create(:pipeline_stage, tenant: tenant, pipeline: pipeline, name: "Nueva", position: 0)
      sector = create(:tenant_field_definition, :select, tenant: tenant, entity: "contact", key: "sector",
                                                         label: "Sector", options: [ "Salud", "Educación" ])
      create(:tenant_field_definition, tenant: tenant, entity: "opportunity", key: "presupuesto",
                                       label: "Presupuesto", field_type: "currency")
      mapping = { "0" => "full_name", "1" => "email", "2" => "ignore", "3" => "contact:sector",
                  "4" => "opportunity:presupuesto", "5" => "notes" }

      result = importer(file_with(csv), filename: "b.csv", mapping: mapping).call

      expect(result.errors).to be_empty
      c = contact("maria@e.co")
      expect(c).to have_attributes(first_name: "María del Carmen", last_name: "López", notes: "Vendedor: Carlos")
      expect(c.custom_fields).to eq(sector.key => "Salud")
      expect(c.notes).not_to include("A-17")
      opp = ActsAsTenant.with_tenant(tenant) { c.opportunities.first }
      expect(opp.custom_fields).to include("presupuesto" => 1_200_000)
    end

    it "«Crear campo nuevo» crea el campo del contacto y guarda el valor (admin)" do
      result = importer(file_with(csv), filename: "b.csv", mapping: { "5" => "new_field" }).call

      expect(result.created_fields).to eq([ "Vendedor" ])
      field = TenantFieldDefinition.find_by(tenant: tenant, entity: "contact", key: "vendedor")
      expect(field).to have_attributes(label: "Vendedor", field_type: "text")
      expect(contact("maria@e.co").custom_fields).to include("vendedor" => "Carlos")
    end

    it "un consultor no puede crear campos: la columna va a Notas" do
      importer(file_with(csv), filename: "b.csv", user: consultant, mapping: { "5" => "new_field" }).call

      expect(TenantFieldDefinition.where(tenant: tenant, key: "vendedor")).to be_empty
      expect(contact("maria@e.co").notes).to include("Vendedor: Carlos")
    end

    it "valor inválido para el campo → queda en Notas con aviso" do
      create(:tenant_field_definition, tenant: tenant, entity: "contact", key: "fecha_compra",
                                       label: "Fecha de compra", field_type: "date")
      result = importer(file_with("Nombre,Correo,Fecha de compra\nAna,ana@e.co,pronto\nBeto,beto@e.co,15/03/2026\n"),
                        filename: "b.csv").call

      expect(result.warnings.map { |w| w[:message] }).to include(a_string_matching(/«pronto» no es válido para «Fecha de compra»/))
      expect(contact("ana@e.co").notes).to eq("Fecha de compra: pronto")
      expect(contact("beto@e.co").custom_fields).to eq("fecha_compra" => "2026-03-15")
    end
  end

  describe "formato uniforme" do
    it "segundo teléfono de la celda o de otra columna queda en Notas" do
      csv = "Nombre,Celular,Teléfono fijo,Correo\nAna,300 123 4567 / 310 765 4321,6014567890,ana@e.co\n"
      importer(file_with(csv), filename: "b.csv").call

      c = contact("ana@e.co")
      expect(c.phone_e164).to eq("+573001234567")
      expect(c.notes.split("\n")).to contain_exactly("Teléfono fijo: 6014567890", "Otro teléfono: 310 765 4321")
    end

    it "nombres y ciudad en mayúsculas o minúsculas quedan con mayúscula inicial; lo mixto se respeta" do
      csv = "Nombres,Apellidos,Ciudad,Correo\nJUAN CARLOS,DE LA CRUZ,BOGOTÁ,a@e.co\nLuis,McDonald,santa marta,b@e.co\n"
      importer(file_with(csv), filename: "b.csv").call

      expect(contact("a@e.co")).to have_attributes(first_name: "Juan Carlos", last_name: "De la Cruz", city: "Bogotá")
      expect(contact("b@e.co")).to have_attributes(last_name: "McDonald", city: "Santa Marta")
    end

    it "«Tipo» persona jurídica → empresa" do
      importer(file_with("Razón social,Tipo,Correo\nAcme S.A.S.,Persona jurídica,c@e.co\n"), filename: "b.csv").call
      expect(contact("c@e.co")).to have_attributes(kind: "company", company_name: "Acme S.A.S.")
    end
  end

  # Estructura de la base comercial de referencia (Excel de dirección, 20/11/2026).
  describe "base comercial con la estructura de referencia" do
    let!(:pipeline) do
      ActsAsTenant.with_tenant(tenant) do
        tenant.pipelines.update_all(is_default: false)
        create(:pipeline, tenant: tenant, name: "Ventas", is_default: true)
      end
    end
    let!(:nueva) { create(:pipeline_stage, tenant: tenant, pipeline: pipeline, name: "Nuevo", position: 0) }
    let!(:propuesta) { create(:pipeline_stage, tenant: tenant, pipeline: pipeline, name: "Propuesta Enviada", position: 1) }

    before do
      create(:tenant_field_definition, tenant: tenant, entity: "contact", key: "linkedin", label: "LinkedIn")
      create(:tenant_field_definition, tenant: tenant, entity: "contact", key: "web", label: "Web")
      create(:tenant_field_definition, tenant: tenant, entity: "opportunity", key: "tama_o_de_la_empresa",
                                       label: "Numero de empleados", field_type: "number")
      create(:tenant_field_definition, tenant: tenant, entity: "opportunity", key: "norma_iso", label: "Norma ISO")
      create(:tenant_field_definition, tenant: tenant, entity: "opportunity", key: "fecha_envio_propuesta",
                                       label: "Fecha de envío de propuesta", field_type: "date")
    end

    let(:headers) do
      [ "Nombres", "Apellidos", "Cargo", "Celular (con indicativo)", "Correo", "LinkedIn", "Empresa", "Web", "",
        "País", "Ciudad", "Número de empleados", "Normas", "Fuente de lead", "Fecha de envío de propuesta",
        "Fecha de cierre", "Etapa", "Notas" ]
    end
    let(:rows) do
      [
        [ "Diego", "Álzate Cardona", "Director SIG", "+57 317 6799388", "diegoalzate@aysa.com.co", "", "A&S",
          "https://www.aysa.com.co", "", "Colombia", "", "3000", "HSEQ", "Referido", "2025-09-30", "2026-12-15",
          "Propuesta Enviada", "3000 w" ],
        [ "Luis Eduardo", "Del Castillo", "Jefe de Calidad", "+51 991 221 823", "luis@acs.pe", "", "ACS", "", "",
          "Perú", "", "", "", "", "", "", "Propuesta Enviada", "" ],
        [ "", "", "Calidad", "", "calidad@agroinsumos.com", "", "Agroinsumos Alfa", "https://www.agroinsumos.com",
          "", "", "", "", "ISO 9001", "", "2024-07-17", "", "Propuesta Enviada", "" ]
      ]
    end

    it "cada columna llega a su campo sin ajustar nada (la columna sin título y vacía se ignora)" do
      io = xlsx_with("Base" => [ headers, *rows ])
      preview = importer(io, filename: "base.xlsx").preview
      expect(preview[:columns].to_h { |c| [ c[:header], c[:suggested] ] }).to eq(
        "Nombres" => "first_name", "Apellidos" => "last_name", "Cargo" => "position",
        "Celular (con indicativo)" => "phone", "Correo" => "email", "LinkedIn" => "contact:linkedin",
        "Empresa" => "company", "Web" => "contact:web", "País" => "country", "Ciudad" => "city",
        "Número de empleados" => "opportunity:tama_o_de_la_empresa", "Normas" => "opportunity:norma_iso",
        "Fuente de lead" => "origin", "Fecha de envío de propuesta" => "opportunity:fecha_envio_propuesta",
        "Fecha de cierre" => "close_date", "Etapa" => "stage", "Notas" => "notes"
      )

      result = importer(io, filename: "base.xlsx").call
      expect(result.errors).to be_empty
      expect(result.created_count).to eq(3)

      diego = contact("diegoalzate@aysa.com.co")
      expect(diego).to have_attributes(first_name: "Diego", last_name: "Álzate Cardona", job_title: "Director SIG",
                                       phone_e164: "+573176799388", company_name: "A&S", country: "CO",
                                       notes: "3000 w")
      expect(diego.custom_fields).to eq("web" => "https://www.aysa.com.co")
      opp = ActsAsTenant.with_tenant(tenant) { diego.opportunities.first }
      expect(opp.pipeline_stage).to eq(propuesta)
      expect(opp.expected_close_on).to eq(Date.new(2026, 12, 15))
      expect(opp.lead_source.name).to eq("Referido")
      expect(opp.custom_fields).to include("tama_o_de_la_empresa" => 3000, "norma_iso" => "HSEQ",
                                           "fecha_envio_propuesta" => "2025-09-30")

      expect(contact("luis@acs.pe")).to have_attributes(phone_e164: "+51991221823", country: "PE")
      # Sin nombre de persona: queda como contacto de la empresa.
      expect(contact("calidad@agroinsumos.com")).to have_attributes(kind: "company", company_name: "Agroinsumos Alfa",
                                                                    job_title: "Calidad")
    end
  end

  describe Contacts::ImportColumns do
    it "parte nombres completos según la cantidad de palabras" do
      expect(described_class.split_full_name("Juan Pérez")).to eq([ "Juan", "Pérez" ])
      expect(described_class.split_full_name("Ana Pérez Gómez")).to eq([ "Ana", "Pérez Gómez" ])
      expect(described_class.split_full_name("Juan Carlos Pérez Gómez")).to eq([ "Juan Carlos", "Pérez Gómez" ])
      expect(described_class.split_full_name("María del Carmen López")).to eq([ "María del Carmen", "López" ])
      expect(described_class.split_full_name("Ana Pérez de la Torre")).to eq([ "Ana", "Pérez de la Torre" ])
      expect(described_class.split_full_name("Cher")).to eq([ "Cher", nil ])
    end

    it "en listas de opciones acepta el valor que contiene una sola opción" do
      definition = build(:tenant_field_definition, field_type: "select", options: [ "ISO 9001", "ISO 45001", "ISO 14001" ])
      expect(described_class.coerce(definition, "iso 9001")).to eq([ "ISO 9001", true ])
      expect(described_class.coerce(definition, "ISO 45001 / SST")).to eq([ "ISO 45001", true ])
      expect(described_class.coerce(definition, "ISO 9001 y 14001")).to eq([ "ISO 9001", true ])
      expect(described_class.coerce(definition, "HSEQ")).to eq([ nil, false ])
    end

    it "lee números en formato colombiano y en formato inglés" do
      expect(described_class.parse_number("$ 1.200.000")).to eq(1_200_000)
      expect(described_class.parse_number("1,200,000.50")).to eq(1_200_000.5)
      expect(described_class.parse_number("2,5")).to eq(2.5)
      expect(described_class.parse_number("abc")).to be_nil
    end
  end
end
