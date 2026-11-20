# frozen_string_literal: true

module Contacts
  # ==========================================================================
  # Importación masiva de contactos desde la base que tenga cada empresa
  # (Excel .xlsx/.xls o CSV), con la estructura que tenga.
  #
  #   1. `preview` lee el archivo (ImportFile) y sugiere a dónde va cada columna
  #      (ImportColumns): campo estándar, campo personalizado o Notas.
  #   2. El usuario ajusta el mapeo en la SPA y `call` importa con ese mapeo
  #      (`mapping: { "0" => "email", "3" => "contact:sector", "5" => "ignore" }`).
  #      Sin mapeo se usan las sugerencias (compatibilidad con la plantilla y la API).
  #
  # Todo queda con el mismo formato sin importar cómo venía: nombres con
  # mayúscula inicial, nombre completo partido en nombres/apellidos, celular en
  # E.164, país ISO, cédula/NIT limpios, correo en minúsculas. Lo que no tiene
  # campo en el CRM va a Notas como «Título: valor» (no se pierde nada).
  #
  # Etapa (stage / etapa / estado / fase) → etapa del pipeline por defecto
  # (sin distinguir mayúsculas ni tildes; si no existe, primera etapa + aviso).
  # ==========================================================================
  class SpreadsheetImporter
    MAX_ROWS = 2000
    PREVIEW_SAMPLES = 3

    # Plantilla oficial (ContactsController#import_template), en el orden de la base
    # comercial de referencia. Los campos personalizados del tenant se intercalan:
    # los del contacto después de «Empresa» y los de la oportunidad después de «Ciudad».
    TEMPLATE_CONTACT_HEADERS = [ "Nombres", "Apellidos", "Cédula o NIT", "Cargo", "Celular (con indicativo)", "Correo",
                                 "Empresa" ].freeze
    TEMPLATE_LOCATION_HEADERS = [ "País", "Ciudad" ].freeze
    TEMPLATE_DEAL_HEADERS = [ "Origen del lead", "Fecha de cierre", "Etapa", "Notas" ].freeze

    # @return [Array<String>] títulos de la hoja «Contactos» para este tenant
    def self.template_headers(tenant)
      defs = TenantFieldDefinition.where(tenant: tenant).active.ordered.to_a
      contact_fields = defs.select { |d| d.entity == "contact" }.map(&:label)
      deal_fields = defs.select { |d| d.entity == "opportunity" }.map(&:label)
      (TEMPLATE_CONTACT_HEADERS + contact_fields + TEMPLATE_LOCATION_HEADERS + deal_fields + TEMPLATE_DEAL_HEADERS).uniq
    end

    # «Origen del lead» → tipo de LeadSource cuando hay que crear la fuente (palabras sin tildes).
    ORIGIN_KIND_HINTS = {
      "whatsapp" => "whatsapp", "facebook" => "meta", "instagram" => "meta", "meta" => "meta",
      "google" => "google", "landing" => "web", "web" => "web", "pagina" => "web", "sitio" => "web",
      "referido" => "referral", "referencia" => "referral", "recomendado" => "referral"
    }.freeze

    # País por nombre (sin tildes, minúsculas) → ISO 3166-1 alfa-2. También se aceptan códigos de 2 letras.
    COUNTRY_CODES = {
      "colombia" => "CO", "mexico" => "MX", "peru" => "PE", "ecuador" => "EC", "venezuela" => "VE",
      "chile" => "CL", "argentina" => "AR", "panama" => "PA", "costa rica" => "CR", "guatemala" => "GT",
      "honduras" => "HN", "el salvador" => "SV", "nicaragua" => "NI", "bolivia" => "BO", "paraguay" => "PY",
      "uruguay" => "UY", "republica dominicana" => "DO", "puerto rico" => "PR", "cuba" => "CU",
      "brasil" => "BR", "espana" => "ES", "estados unidos" => "US", "eeuu" => "US", "ee.uu." => "US",
      "usa" => "US", "canada" => "CA"
    }.freeze
    DEFAULT_COUNTRY = "CO"

    # Varios teléfonos en una celda: «300 123 4567 / 310 765 4321».
    PHONE_SPLIT = %r{\s*(?:[/;,|]|\s-\s|\sy\s|\so\s)\s*}

    COMPANY_WORDS = [ "company", "empresa", "organizacion", "juridica", "persona juridica" ].freeze
    PERSON_WORDS = [ "person", "persona", "individual", "contacto", "natural", "persona natural" ].freeze

    # warnings: filas importadas con algún ajuste (p.ej. etapa desconocida).
    # created_fields: etiquetas de los campos creados desde columnas («Crear campo nuevo»).
    Result = Struct.new(:created_count, :skipped_count, :errors, :warnings, :created_fields, keyword_init: true) do
      def warnings = self[:warnings] || []
      def created_fields = self[:created_fields] || []
    end

    def initialize(tenant:, user:, io:, filename: nil, mapping: nil)
      @tenant   = tenant
      @user     = user
      @io       = io
      @filename = filename
      @mapping  = (mapping || {}).to_h.to_h { |k, v| [ k.to_s, v.to_s ] }
    end

    # Vista previa: columnas del archivo con ejemplos y destino sugerido.
    # @raise [ImportFile::Error]
    def preview
      table = ImportFile.read(io: @io, filename: @filename)
      ActsAsTenant.with_tenant(@tenant) do
        columns = table.headers.each_with_index.map do |header, j|
          {
            index:     j,
            header:    header,
            samples:   table.rows.map { |r| r[j].to_s.strip }.reject(&:blank?).first(PREVIEW_SAMPLES),
            suggested: suggested_target(table, j)
          }
        end
        {
          filename:          @filename.to_s,
          sheet_name:        table.sheet_name,
          header_row:        table.header_row,
          total_rows:        table.rows.count { |r| r.any?(&:present?) },
          max_rows:          MAX_ROWS,
          columns:           columns.reject { |c| c[:samples].empty? && c[:header].start_with?("Columna ") },
          targets:           ImportColumns.targets(definitions, can_create_fields: can_create_fields?),
          can_create_fields: can_create_fields?
        }
      end
    end

    def call
      table = ImportFile.read(io: @io, filename: @filename)
      return error_result("Máximo #{MAX_ROWS} filas de datos (sin contar los títulos)") if table.rows.size > MAX_ROWS

      errors = []
      warnings = []
      created_count = 0
      skipped_count = 0

      ActsAsTenant.with_tenant(@tenant) do
        targets = resolve_targets(table)
        @definitions_by_target = definitions.index_by { |d| ImportColumns.custom_target(d) }

        table.rows.each_with_index do |row, idx|
          line_no = table.line_no(idx)
          data = collect_row(row, table, targets, line_no, warnings)
          attrs = build_attrs(data, line_no, warnings)
          if attrs.nil?
            skipped_count += 1
            next
          end

          h = data[:standard]
          stage = resolve_stage(h["stage"], line_no, warnings)
          lead_source = resolve_lead_source(h["origin"])
          contact = @tenant.contacts.new(attrs.merge(owner_user: @user))
          contact.save!
          contact.record_origin!("import", h["origin"]) if h["origin"].present?
          Contacts::ProspectOpportunityCreator.call(contact: contact, actor: @user, stage: stage,
                                                    origin: "contact_import", lead_source: lead_source,
                                                    custom_fields: data[:opportunity_fields],
                                                    expected_close_on: data[:close_on])
          created_count += 1
        rescue ActiveRecord::RecordInvalid => e
          errors << { row: line_no, message: e.record.errors.full_messages.join(", ") }
        rescue StandardError => e
          errors << { row: line_no, message: e.message.to_s.truncate(200) }
        end
      end

      Result.new(created_count: created_count, skipped_count: skipped_count, errors: errors,
                 warnings: warnings, created_fields: @created_fields || [])
    rescue ImportFile::Error => e
      error_result(e.message)
    end

    # Etapas del pipeline por defecto (mismo que usa ProspectOpportunityCreator).
    def self.default_pipeline(tenant)
      tenant.pipelines.find_by(is_default: true) || tenant.pipelines.first
    end

    def self.normalize_stage_name(name)
      I18n.transliterate(name.to_s).downcase.squish
    end

    private

    def error_result(message, row: 0)
      Result.new(created_count: 0, skipped_count: 0, errors: [ { row: row, message: message } ])
    end

    # ---- Mapeo ---------------------------------------------------------------

    def definitions
      @definitions ||= TenantFieldDefinition.where(tenant: @tenant).active.ordered.to_a
    end

    def can_create_fields?
      return @can_create_fields if defined?(@can_create_fields)

      @can_create_fields = @user.present? && TenantFieldDefinitionPolicy.new(@user, TenantFieldDefinition).create?
    end

    def suggested_target(table, index)
      ImportColumns.suggest(table.headers[index], table.suggestions[index], definitions)
    end

    # Destino final de cada columna: el que eligió el usuario (si es válido) o el sugerido.
    def resolve_targets(table)
      table.headers.each_index.map do |j|
        chosen = @mapping[j.to_s]
        target =
          if chosen.present? && ImportColumns.valid_target?(chosen, definitions, can_create_fields: can_create_fields?)
            chosen
          else
            suggested_target(table, j)
          end
        target == "new_field" ? create_field_for(table.headers[j], table.rows.map { |r| r[j] }) : target
      end
    end

    # «Crear campo nuevo»: campo del contacto con el título de la columna; el tipo
    # (fecha, número o texto) sale de sus valores. Si ya existe esa clave, se reutiliza.
    def create_field_for(header, values)
      key = I18n.transliterate(header.to_s).downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")
      key = "campo_#{key}" unless key.match?(/\A[a-z]/)
      scope = TenantFieldDefinition.where(tenant: @tenant, entity: "contact")
      field = scope.find_by(key: key.first(60)) || begin
        label = header.to_s.squish.first(120)
        (@created_fields ||= []) << label
        scope.create!(key: key.first(60), label: label, field_type: ImportColumns.infer_field_type(values), position: scope.maximum(:position).to_i + 1)
      end
      field.update!(active: true) unless field.active?
      @definitions = nil # que el campo quede entre los destinos válidos
      ImportColumns.custom_target(field)
    end

    # Reparte los valores de la fila según el destino de cada columna.
    def collect_row(row, table, targets, line_no, warnings)
      standard = {}
      notes = []
      contact_fields = {}
      opportunity_fields = {}
      close_on = nil

      row.each_with_index do |raw, j|
        value = raw.to_s.strip
        next if value.blank?

        header = table.headers[j]
        target = targets[j]
        if target == "ignore"
          next
        elsif target == "close_date"
          close_on ||= ImportColumns.parse_date(value)
          next if close_on

          warnings << { row: line_no, message: "«#{header}» = «#{value}» no es una fecha (usa AAAA-MM-DD o DD/MM/AAAA); quedó en Notas" }
          notes << "#{header}: #{value}"
        elsif target == "notes"
          notes << (table.suggestions[j] == "notes" ? value : "#{header}: #{value}")
        elsif ImportColumns::STANDARD.key?(target)
          if standard[target].blank?
            standard[target] = value
          else
            notes << "#{header}: #{value}" # 2.ª columna al mismo campo (p.ej. otro teléfono)
          end
        elsif (definition = @definitions_by_target[target])
          coerced, ok = ImportColumns.coerce(definition, value)
          if ok
            (definition.entity == "contact" ? contact_fields : opportunity_fields)[definition.key] = coerced
          else
            warnings << { row: line_no, message: "«#{header}» = «#{value}» no es válido para «#{definition.label}»; quedó en Notas" }
            notes << "#{header}: #{value}"
          end
        else
          notes << "#{header}: #{value}"
        end
      end

      { standard: standard, notes: notes, contact_fields: contact_fields, opportunity_fields: opportunity_fields,
        close_on: close_on }
    end

    # ---- Formato uniforme ------------------------------------------------------

    # @return [Hash, nil] nil si la fila no trae nada que importar
    def build_attrs(data, line_no, warnings)
      h = data[:standard].dup
      notes = data[:notes].dup
      return nil if h.values.all?(&:blank?) && notes.empty? && data[:contact_fields].empty? &&
                    data[:opportunity_fields].empty? && data[:close_on].nil?

      # Nombre completo → nombres + apellidos.
      if h["full_name"].present? && h["first_name"].blank?
        h["first_name"], last = ImportColumns.split_full_name(h["full_name"])
        h["last_name"] = last if h["last_name"].blank?
      end

      document = Contacts::DocumentId.classify(h["document_id"])
      kind = infer_kind(h, document)

      # País: nombre («Colombia») o código («CO»); si no viene, se toma del indicativo
      # del celular; si tampoco, Colombia.
      country_hint = resolve_country(h["country"])
      phone, phone_country, other_phones = pick_phone(h["phone"], country_hint || DEFAULT_COUNTRY)
      country = country_hint || phone_country || DEFAULT_COUNTRY
      notes.concat(other_phones.map { |p| "Otro teléfono: #{p}" })

      if h["country"].present? && country_hint.nil?
        warnings << { row: line_no, message: "país «#{h['country']}» no reconocido; se usó #{country}" }
      end
      if h["phone"].present? && phone.nil?
        warnings << { row: line_no, message: "celular «#{h['phone']}» no es válido (escríbelo con indicativo, ej. +573001234567); se importó sin celular" }
      end

      email = safe_email(h["email"])
      if h["email"].present? && email.nil?
        warnings << { row: line_no, message: "email «#{h['email']}» no es válido; se importó sin email" }
      end

      attrs = {
        email:         email,
        phone_e164:    phone,
        city:          ImportColumns.proper_case(h["city"]),
        country:       country,
        notes:         notes.join("\n").presence,
        document_id:   document&.number,
        custom_fields: data[:contact_fields].presence,
        job_title:     h["position"].to_s.squish.presence,
        source_kind:   "import",
        source_label:  source_label
      }

      company = h["company"].to_s.squish.presence
      if kind == "company"
        attrs[:kind] = "company"
        # Con NIT, «Nombres» (+ «Apellidos») es la razón social.
        attrs[:company_name] = company || [ h["first_name"], h["last_name"] ].compact_blank.join(" ").squish.presence
      else
        attrs[:kind] = "person"
        attrs[:first_name] = ImportColumns.proper_case(h["first_name"])
        attrs[:last_name] = ImportColumns.proper_case(h["last_name"])
        attrs[:company_name] = company
      end

      attrs.compact
    end

    def source_label
      @source_label ||=
        if @filename.to_s.downcase.end_with?(".xlsx", ".xls")
          @filename.present? ? "Excel: #{File.basename(@filename)}" : "Excel import"
        else
          @filename.present? ? "CSV: #{File.basename(@filename)}" : "CSV import"
        end
    end

    # Prioridad: columna «Tipo» explícita → Cédula (persona) o NIT (empresa) →
    # solo «Empresa» sin nombre → persona.
    def infer_kind(h, document = nil)
      raw = I18n.transliterate(h["kind"].to_s.downcase.squish)
      return "company" if COMPANY_WORDS.include?(raw)
      return "person" if PERSON_WORDS.include?(raw)
      return document.kind if document

      return "company" if h["first_name"].blank? && h["last_name"].blank? && h["full_name"].blank? && h["company"].present?

      "person"
    end

    # Primer número válido de la celda; los demás van a Notas.
    # @return [Array(String|nil, String|nil, Array<String>)] [e164, país, otros]
    def pick_phone(raw, country)
      return [ nil, nil, [] ] if raw.blank?

      parts = raw.to_s.split(PHONE_SPLIT).map(&:strip).compact_blank
      parts = [ raw.to_s ] if parts.empty?
      parts.each_with_index do |part, i|
        e164, iso = safe_phone(part, country)
        return [ e164, iso, parts.reject.with_index { |_, k| k == i } ] if e164
      end
      [ nil, nil, [] ]
    end

    # Normaliza a E.164. Acepta «+573001234567», «+57 300 123 4567» y también el
    # número sin «+» que deja Excel al guardarlo como número (573001234567).
    # @return [Array(String, String), Array(nil, nil)] [e164, país ISO del número]
    def safe_phone(raw, country = DEFAULT_COUNTRY)
      return [ nil, nil ] if raw.blank?

      cleaned = raw.to_s.gsub(/[\s\-\(\)\.]+/, "")
      candidates = [ Phonelib.parse(cleaned, country) ]
      candidates << Phonelib.parse("+#{cleaned}") if !cleaned.start_with?("+") && cleaned.gsub(/\D/, "").length >= 11
      parsed = candidates.find(&:valid?)
      parsed ? [ parsed.e164, parsed.country ] : [ nil, nil ]
    end

    # ---- Etapa y origen --------------------------------------------------------

    def default_pipeline
      return @default_pipeline if defined?(@default_pipeline)

      @default_pipeline = self.class.default_pipeline(@tenant)
    end

    def stages_by_name
      @stages_by_name ||= (default_pipeline&.pipeline_stages&.where(discarded_at: nil)&.order(:position) || [])
                          .index_by { |st| self.class.normalize_stage_name(st.name) }
    end

    # nil → primera etapa (la decide ProspectOpportunityCreator).
    def resolve_stage(raw, line_no, warnings)
      return nil if raw.blank?

      stage = stages_by_name[self.class.normalize_stage_name(raw)]
      return stage if stage

      first = stages_by_name.values.first&.name || "la primera etapa"
      warnings << {
        row:     line_no,
        message: "etapa «#{raw}» no existe en «#{default_pipeline&.name}»; quedó en «#{first}»"
      }
      nil
    end

    # «Origen del lead» → fuente del tenant (por nombre, sin tildes ni mayúsculas).
    # Si no existe se crea, para que el origen quede en la oportunidad y en los
    # reportes/exportaciones; queda editable en Ajustes → Fuentes de lead.
    def resolve_lead_source(raw)
      name = raw.to_s.squish
      return nil if name.blank?

      @lead_sources ||= @tenant.lead_sources.to_a.index_by { |ls| self.class.normalize_stage_name(ls.name) }
      key = self.class.normalize_stage_name(name)
      @lead_sources[key] ||= @tenant.lead_sources.create!(name: name, kind: lead_source_kind_for(key))
    rescue ActiveRecord::RecordInvalid
      @tenant.lead_sources.where("LOWER(name) = ?", name.downcase).first
    end

    def lead_source_kind_for(normalized)
      ORIGIN_KIND_HINTS.each { |word, kind| return kind if normalized.include?(word) }
      "manual"
    end

    def resolve_country(raw)
      return nil if raw.blank?

      value = raw.to_s.strip
      return value.upcase if value.match?(/\A[A-Za-z]{2}\z/)

      COUNTRY_CODES[I18n.transliterate(value).downcase.squish]
    end

    # Devuelve el email si tiene formato válido; nil en caso contrario.
    def safe_email(raw)
      addr = raw.to_s.strip.downcase.presence
      return nil if addr.nil?

      addr =~ URI::MailTo::EMAIL_REGEXP ? addr : nil
    end
  end
end
