# frozen_string_literal: true

module Exports
  # ==========================================================================
  # Exports::Columns — columnas legibles de las exportaciones (CSV/XLSX).
  # ==========================================================================
  # Antes se volcaban los atributos crudos de la tabla en orden alfabético:
  # salían el celular y la cédula cifrados (`*_ciphertext`), índices ciegos,
  # ids internos y sin el origen del lead. Ahora cada recurso tiene columnas en
  # español con la estructura de la plantilla de importación (la de Frank:
  # Nombres … Empresa, campos propios, País, Ciudad, Origen, Fecha de cierre,
  # Etapa, Notas) + contexto. Los contactos se reimportan sin perder datos.
  # ==========================================================================
  module Columns
    ORIGIN_KIND_LABELS = {
      "manual" => "Creado en el CRM", "import" => "Importación", "web" => "Landing", "meta" => "Meta Ads",
      "google" => "Google Ads", "whatsapp" => "WhatsApp", "blog" => "Blog", "referral" => "Referido"
    }.freeze

    STATUS_LABELS = {
      "new_lead" => "Nuevo", "contacted" => "Contactado", "qualified" => "Calificado", "proposal" => "Propuesta",
      "negotiation" => "Negociación", "won" => "Ganada", "lost" => "Perdida", "merged" => "Fusionada"
    }.freeze

    TEMPERATURE_LABELS = { "cold" => "Frío", "warm" => "Tibio", "hot" => "Caliente" }.freeze

    module_function

    # Columnas de contexto que la importación ignora al volver a subir el archivo.
    CONTEXT_HEADERS = [ "Tipo", "Historial de orígenes", "Creado" ].freeze

    # País en la exportación: el nombre que la importación reconoce (o el código).
    COUNTRY_NAMES = {
      "CO" => "Colombia", "MX" => "México", "PE" => "Perú", "EC" => "Ecuador", "VE" => "Venezuela",
      "CL" => "Chile", "AR" => "Argentina", "PA" => "Panamá", "CR" => "Costa Rica", "GT" => "Guatemala",
      "HN" => "Honduras", "SV" => "El Salvador", "NI" => "Nicaragua", "BO" => "Bolivia", "PY" => "Paraguay",
      "UY" => "Uruguay", "DO" => "República Dominicana", "PR" => "Puerto Rico", "CU" => "Cuba",
      "BR" => "Brasil", "ES" => "España", "US" => "Estados Unidos", "CA" => "Canadá"
    }.freeze

    # @return [Array<[String, Proc]>] [encabezado, ->(record) { valor }]
    def for(resource)
      case resource.to_s
      when "contacts"      then contact_columns
      when "opportunities" then opportunity_columns
      else raise ArgumentError, "Recurso no soportado: #{resource}"
      end
    end

    # Asociaciones a precargar para no hacer N+1 al recorrer el scope.
    def preload(resource)
      case resource.to_s
      when "contacts"      then { opportunities: [ :lead_source, :pipeline_stage ] }
      when "opportunities" then [ :lead_source, :pipeline, :pipeline_stage, :owner_user, { contact: :opportunities } ]
      else []
      end
    end

    # Mismo orden que la plantilla de importación (estructura de Frank) y los
    # campos propios del tenant intercalados: el archivo se reimporta sin perder datos.
    #   Nombres … Empresa | campos del contacto | País, Ciudad | campos de la
    #   oportunidad | Origen del lead, Fecha de cierre, Etapa, Notas | contexto
    def contact_columns
      deal = ->(c) { latest_opportunity(c) }
      contact_part(->(c) { c }) + deal_fields(deal) +
        [
          [ "Origen del lead", ->(c) { contact_origin(c) } ],
          [ "Fecha de cierre", ->(c) { deal.call(c)&.expected_close_on&.iso8601 } ],
          [ "Etapa",           ->(c) { deal.call(c)&.pipeline_stage&.name } ],
          [ "Notas",           ->(c) { c.notes } ],
          [ "Tipo",            ->(c) { kind_label(c) } ],
          [ "Historial de orígenes", ->(c) { origins_text(c) } ],
          [ "Creado",          ->(c) { fmt_time(c.created_at) } ]
        ]
    end

    def opportunity_columns
      [ [ "Oportunidad", ->(o) { o.title } ] ] +
        contact_part(->(o) { o.contact }) + [
          [ "Origen del lead", ->(o) { o.lead_source&.name.presence || contact_origin(o.contact) } ],
          [ "Tipo",           ->(o) { kind_label(o.contact) } ],
          [ "Pipeline",       ->(o) { o.pipeline&.name } ],
          [ "Etapa",          ->(o) { o.pipeline_stage&.name } ],
          [ "Estado",         ->(o) { STATUS_LABELS.fetch(o.status.to_s, o.status) } ],
          [ "Valor estimado", ->(o) { o.estimated_value&.to_f } ],
          [ "Moneda",         ->(o) { o.currency } ],
          [ "Fecha de cierre", ->(o) { o.expected_close_on&.iso8601 } ]
        ] + deal_fields(->(o) { o }) + [
          [ "Temperatura",    ->(o) { TEMPERATURE_LABELS.fetch(o.temperature.to_s, o.temperature) } ],
          [ "Puntaje BANT",   ->(o) { o.bant_score } ],
          [ "Asesor",         ->(o) { o.owner_user&.name } ],
          [ "Creada",         ->(o) { fmt_time(o.created_at) } ],
          [ "Última actividad", ->(o) { fmt_time(o.last_activity_at) } ]
        ]
    end

    # Datos de la persona: Nombres … Empresa, campos del contacto, País y Ciudad.
    def contact_part(contact_of)
      c = ->(r) { contact_of.call(r) }
      [
        [ "Nombres",                  ->(r) { c.call(r)&.then { |x| x.kind_company? ? nil : x.first_name } } ],
        [ "Apellidos",                ->(r) { c.call(r)&.then { |x| x.kind_company? ? nil : x.last_name } } ],
        [ "Cédula o NIT",             ->(r) { c.call(r)&.document_id_safe } ],
        [ "Cargo",                    ->(r) { c.call(r)&.job_title } ],
        [ "Celular (con indicativo)", ->(r) { c.call(r)&.phone_e164_safe } ],
        [ "Correo",                   ->(r) { c.call(r)&.email } ],
        [ "Empresa",                  ->(r) { c.call(r)&.then { |x| company_of(x) } } ]
      ] + custom_columns("contact", c) + [
        [ "País",   ->(r) { c.call(r)&.country&.then { |code| COUNTRY_NAMES.fetch(code.upcase, code) } } ],
        [ "Ciudad", ->(r) { c.call(r)&.city } ]
      ]
    end

    def deal_fields(opportunity_of)
      custom_columns("opportunity", opportunity_of)
    end

    # Un campo propio cuyo título choca con una columna fija se omite (como en la plantilla).
    def custom_columns(entity, record_of)
      field_definitions.select { |d| d.entity == entity }.filter_map do |d|
        next if FIXED_HEADERS.include?(header_key(d.label))

        [ d.label, ->(r) { record_of.call(r)&.then { |rec| custom_value(d, rec) } } ]
      end
    end

    FIXED_HEADERS = (
      Contacts::SpreadsheetImporter::TEMPLATE_CONTACT_HEADERS + Contacts::SpreadsheetImporter::TEMPLATE_LOCATION_HEADERS +
      Contacts::SpreadsheetImporter::TEMPLATE_DEAL_HEADERS + CONTEXT_HEADERS
    ).map { |h| I18n.transliterate(h).downcase.squish }.freeze

    def header_key(label)
      I18n.transliterate(label.to_s).downcase.squish
    end

    def field_definitions
      return [] unless ActsAsTenant.current_tenant

      TenantFieldDefinition.active.ordered.to_a
    end

    def custom_value(definition, record)
      value = (record.custom_fields || {})[definition.key]
      return nil if value.nil? || value.to_s.strip.empty?
      return [ true, "true" ].include?(value) ? "Sí" : "No" if definition.field_type == "boolean"

      value.is_a?(Array) ? value.join(", ") : value
    end

    def company_of(contact)
      contact.company_name.presence || (contact.kind_company? ? contact.first_name : nil)
    end

    def kind_label(contact)
      return nil unless contact

      contact.kind_company? ? "Empresa" : "Persona natural"
    end

    # Oportunidad activa más reciente del contacto (de ella salen etapa, cierre y campos del negocio).
    def latest_opportunity(contact)
      return nil unless contact

      opps = contact.opportunities.to_a
      (opps.reject(&:discarded?).presence || opps).max_by { |o| o.created_at || Time.zone.at(0) }
    end

    # Fuente del lead del contacto: la de su oportunidad más reciente; si no
    # tiene, el primer origen registrado («Importación · Excel: base.xlsx»).
    def contact_origin(contact)
      return nil unless contact

      latest = contact.opportunities.max_by { |o| o.created_at || Time.zone.at(0) }
      latest&.lead_source&.name.presence || origin_label(Array(contact.origins).first) || contact.source_label
    end

    def origins_text(contact)
      Array(contact.origins).filter_map { |o| origin_label(o) }.uniq.join(" | ").presence
    end

    def origin_label(origin)
      return nil if origin.blank?

      kind  = ORIGIN_KIND_LABELS.fetch(origin["kind"].to_s, origin["kind"].to_s)
      label = origin["label"].to_s
      label.blank? || label == "inbound" ? kind : "#{kind} · #{label}"
    end

    def fmt_time(time)
      time&.in_time_zone&.strftime("%Y-%m-%d %H:%M")
    end
  end
end
