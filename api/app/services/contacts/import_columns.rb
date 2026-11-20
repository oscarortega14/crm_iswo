# frozen_string_literal: true

module Contacts
  # ==========================================================================
  # Columnas de la importación: reconoce los títulos con que cada empresa nombra
  # sus datos («Correo», «E-mail personal», «Tel. celular», «Razón social»…) y
  # define a dónde puede ir cada columna en el CRM (destinos del mapeo).
  #
  # Destinos:
  #   "<campo>"             campo estándar del contacto (STANDARD)
  #   "contact:<key>"       campo personalizado del contacto (Ajustes → Campos)
  #   "opportunity:<key>"   campo personalizado de la oportunidad
  #   "new_field"           crear un campo del contacto con el título de la columna (solo admin)
  #   "notes"               guardar en Notas como «Título: valor» (no se pierde)
  #   "ignore"              no importar
  # ==========================================================================
  module ImportColumns
    STANDARD = {
      "first_name"  => "Nombres",
      "last_name"   => "Apellidos",
      "full_name"   => "Nombre completo (se separa en nombres y apellidos)",
      "company"     => "Empresa / razón social",
      "document_id" => "Cédula o NIT",
      "phone"       => "Celular",
      "email"       => "Correo",
      "position"    => "Cargo",
      "city"        => "Ciudad",
      "country"     => "País",
      "kind"        => "Tipo (persona o empresa)",
      "origin"      => "Origen del lead",
      "stage"       => "Etapa del pipeline",
      "close_date"  => "Fecha de cierre (oportunidad)",
      "notes"       => "Notas"
    }.freeze

    SPECIAL = {
      "new_field" => "Crear campo nuevo del contacto",
      "ignore"    => "No importar"
    }.freeze

    CUSTOM_PREFIXES = %w[contact opportunity].freeze

    # Títulos exactos (en minúsculas, sin tildes ni paréntesis).
    EXACT = {
      "first_name"  => [ "nombre", "nombres", "first_name", "firstname", "first name", "primer nombre" ],
      "last_name"   => [ "apellido", "apellidos", "last_name", "lastname", "last name" ],
      "full_name"   => [ "nombre y apellido", "nombre_y_apellido", "nombre completo", "nombre_completo", "full_name",
                         "fullname", "full name", "nombre y apellidos", "nombres y apellidos", "name" ],
      "email"       => [ "email", "correo", "e-mail", "mail", "correo electronico", "correo_electronico" ],
      "phone"       => [ "telefono", "phone", "tel", "tel.", "movil", "celular", "cel", "cel.", "whatsapp", "mobile" ],
      "company"     => [ "empresa", "company", "company_name", "razon_social", "cliente", "razon social", "compania",
                         "organizacion", "entidad" ],
      "position"    => [ "cargo", "position", "job_title", "puesto", "job title", "ocupacion" ],
      "city"        => [ "ciudad", "city", "municipio" ],
      "country"     => [ "pais", "country" ],
      "kind"        => [ "tipo", "kind", "clase", "tipo de persona", "tipo persona" ],
      "notes"       => [ "notas", "notes", "observaciones", "observacion", "comentarios", "comentario", "nota" ],
      "document_id" => [ "cc", "cedula", "nit", "documento", "cedula o nit", "cc o nit", "cc/nit", "cedula/nit",
                         "numero de documento", "document_id", "identificacion", "no. documento", "nro documento" ],
      "origin"      => [ "origen", "origen del lead", "fuente", "fuente del lead", "origen o fuente",
                         "origen o fuente del lead", "lead source", "source", "canal" ],
      "stage"       => [ "etapa", "stage", "estado", "fase", "etapa del pipeline", "etapa_pipeline", "pipeline_stage" ],
      "close_date"  => [ "fecha de cierre", "fecha cierre", "fecha de cierre esperada", "cierre", "expected_close_on",
                         "close date" ]
    }.freeze
    EXACT_INDEX = EXACT.flat_map { |key, names| names.map { |n| [ n, key ] } }.to_h.freeze

    # Si no coincide exacto, por palabras (el orden importa: «Correo de la empresa» es correo).
    FUZZY = [
      [ "email",       /\b(correo|e-?mail|mail)\b/ ],
      [ "phone",       /\b(celular|telefono|tel|movil|whatsapp|cel)\b/ ],
      [ "document_id", /\b(cedula|nit|documento|identificacion)\b/ ],
      [ "company",     /\b(empresa|razon social|compania|organizacion)\b/ ],
      [ "full_name",   /\bnombres?\b.*\bapellidos?\b|\bnombre completo\b/ ],
      [ "last_name",   /\bapellidos?\b/ ],
      # «Nombre del cliente», «Nombre contacto»… suelen traer nombre y apellido juntos.
      [ "full_name",   /\Anombres?\b/ ],
      [ "city",        /\b(ciudad|municipio)\b/ ],
      [ "country",     /\bpais\b/ ],
      [ "position",    /\b(cargo|puesto)\b/ ],
      [ "origin",      /\b(origen|fuente)\b/ ],
      [ "close_date",  /\bcierre\b/ ],
      [ "stage",       /\b(etapa|fase)\b/ ],
      [ "notes",       /\b(observaci|notas?|comentarios?)/ ]
    ].freeze

    module_function

    # Título en minúsculas, sin tildes, sin espacios raros ni «(…)» al final.
    def normalize(header)
      s = header.to_s.gsub(/[[:space:]]+/, " ").strip.downcase
      I18n.transliterate(s.sub(/\s*\(.*\)\s*\z/, "")).strip
    end

    # @return [String, nil] clave de STANDARD o nil si no se reconoce
    def standard_key(header)
      s = normalize(header)
      return nil if s.blank?

      EXACT_INDEX[s] || EXACT_INDEX[s.tr("_", " ")] || FUZZY.find { |_, re| s.match?(re) }&.first
    end

    # Destino sugerido para una columna, en este orden:
    #   1. campo personalizado con el mismo nombre («Número de empleados»);
    #   2. campo estándar reconocido («Correo», «Tel. celular»…);
    #   3. campo personalizado parecido, aunque cambie el plural o le sobre una
    #      palabra («Normas» ↔ «Norma ISO»);
    #   4. Notas, para no perder nada.
    # Las columnas de contexto de una exportación del CRM se ignoran.
    def suggest(header, standard, definitions)
      words = label_words(header)
      exact = definitions.find { |d| label_words(d.label) == words || d.key == words.join("_") } if words.any?
      return custom_target(exact) if exact
      return "ignore" if EXPORT_CONTEXT_WORDS.include?(words)
      return standard if standard.present?

      similar = definitions.find do |d|
        other = label_words(d.label)
        words.any? && other.any? && other.first == words.first && (words.size == 1 || other.size == 1)
      end
      similar ? custom_target(similar) : "notes"
    end

    STOP_WORDS = %w[de del la las los el y e en por para con a].freeze

    # «Historial de orígenes» y «Creado» (exportación de contactos): datos del CRM, no de la persona.
    EXPORT_CONTEXT_WORDS = [ %w[historial origen], %w[creado] ].freeze

    # «Número de empleados» → ["numero", "empleado"]; «Normas» → ["norma"]
    def label_words(text)
      normalize(text).scan(/[a-z0-9]+/).reject { |w| STOP_WORDS.include?(w) }.map { |w| w.length > 3 ? w.sub(/(es|s)\z/, "") : w }
    end

    # Tipo para «Crear campo nuevo» según los valores de la columna.
    def infer_field_type(values)
      values = values.map { |v| v.to_s.strip }.reject(&:blank?)
      return "text" if values.empty?
      return "date" if values.all? { |v| parse_date(v) }
      return "number" if values.all? { |v| v.match?(/\A[$\s]*-?[\d.,]+\s*%?\z/) && parse_number(v) }

      "text"
    end

    def custom_target(definition) = "#{definition.entity}:#{definition.key}"

    # Archivo sin títulos: deduce cada columna por sus valores.
    def infer_from_values(rows, width)
      sample = rows.first(20)
      used = Set.new
      Array.new(width) do |j|
        values = sample.map { |r| r[j].to_s.strip }.reject(&:blank?)
        next nil if values.empty?

        type =
          if values.count { |v| v.include?("@") } > values.size / 3 then "email"
          elsif values.count { |v| v.gsub(/\D/, "").match?(/\A(57)?3\d{9}\z|\A\+?\d{10,13}\z/) } > values.size / 3 then "phone"
          elsif values.count { |v| v.gsub(/[\s.\-]/, "").match?(/\A\d{5,12}\z/) } > values.size / 2 then "document_id"
          elsif values.count { |v| v.match?(/[[:alpha:]]/) && v.include?(" ") } > values.size / 2 then "full_name"
          end
        next nil if type.nil? || used.include?(type)

        used << type
        type
      end
    end

    # Opciones del selector de la vista previa.
    def targets(definitions, can_create_fields:)
      list = STANDARD.map { |value, label| { value: value, label: label, group: "Datos del contacto" } }
      definitions.each do |d|
        group = d.entity == "contact" ? "Campos del contacto" : "Campos de la oportunidad"
        list << { value: custom_target(d), label: d.label, group: group }
      end
      list << { value: "new_field", label: SPECIAL["new_field"], group: "Otros" } if can_create_fields
      list << { value: "ignore", label: SPECIAL["ignore"], group: "Otros" }
      list
    end

    def valid_target?(target, definitions, can_create_fields:)
      return true if STANDARD.key?(target) || target == "ignore"
      return can_create_fields if target == "new_field"

      definitions.any? { |d| custom_target(d) == target }
    end

    # ---- Formato uniforme ---------------------------------------------------

    PARTICLES = %w[de del la las los y e da di van von].freeze

    # «JUAN PÉREZ» / «juan pérez» → «Juan Pérez». Si ya viene con mayúsculas y
    # minúsculas mezcladas, se respeta como está (p.ej. «McDonald»).
    def proper_case(value)
      text = value.to_s.squish
      return text.presence unless text.match?(/[[:alpha:]]/)
      return text unless text == text.upcase || text == text.downcase

      text.downcase.split(" ").each_with_index.map do |word, i|
        i.positive? && PARTICLES.include?(word) ? word : word.sub(/\A[[:alpha:]]/, &:upcase).gsub(/-([[:alpha:]])/) { "-#{::Regexp.last_match(1).upcase}" }
      end.join(" ")
    end

    # «Juan Carlos Pérez Gómez» → ["Juan Carlos", "Pérez Gómez"]
    # «Ana Pérez Gómez»         → ["Ana", "Pérez Gómez"]
    # «María del Carmen Ruiz»   → ["María del Carmen", "Ruiz"] (las partículas van con la palabra siguiente)
    def split_full_name(full)
      tokens = []
      pending = []
      full.to_s.squish.split(" ").each do |word|
        if PARTICLES.include?(word.downcase)
          pending << word
        else
          tokens << (pending + [ word ]).join(" ")
          pending = []
        end
      end
      tokens[-1] = [ tokens[-1], *pending ].compact.join(" ") if pending.any? && tokens.any?
      return [ nil, nil ] if tokens.empty?

      # 3 palabras: «Ana Pérez Gómez» (1 nombre); pero «María del Carmen López» (nombre compuesto).
      first_count =
        if tokens.size >= 4 then 2
        elsif tokens.size == 3 && PARTICLES.include?(tokens[1].split(" ").first.downcase) then 2
        else 1
        end
      [ tokens.first(first_count).join(" "), tokens.drop(first_count).join(" ").presence ]
    end

    # ---- Campos personalizados ---------------------------------------------

    TRUE_WORDS = %w[si sí s yes y true verdadero 1 x].freeze
    FALSE_WORDS = %w[no n false falso 0].freeze

    # @return [Array(Object, Boolean)] [valor convertido, true si el valor era válido]
    def coerce(definition, raw)
      value = raw.to_s.strip
      case definition.field_type
      when "number", "currency"
        number = parse_number(value)
        [ number, !number.nil? ]
      when "date"
        date = parse_date(value)
        [ date&.iso8601, !date.nil? ]
      when "boolean"
        word = I18n.transliterate(value.downcase)
        return [ true, true ] if TRUE_WORDS.include?(word)
        return [ false, true ] if FALSE_WORDS.include?(word)

        [ nil, false ]
      when "select"
        option = match_option(definition.options, value)
        [ option, !option.nil? ]
      else
        [ value, true ]
      end
    end

    # Opción igual (sin tildes ni mayúsculas) o, si no, la única opción contenida en
    # el valor: «ISO 45001 / SST» → «ISO 45001».
    def match_option(options, value)
      options = Array(options).map(&:to_s)
      v = normalize(value)
      exact = options.find { |o| normalize(o) == v }
      return exact if exact

      contained = options.select { |o| (n = normalize(o)).present? && v.match?(/(?<![a-z0-9])#{Regexp.escape(n)}(?![a-z0-9])/) }
      contained.one? ? contained.first : nil
    end

    # «$ 1.200.000», «1,200,000.50», «1200000,5», «2.5 %» → número
    def parse_number(value)
      s = value.to_s.gsub(/[^\d.,\-]/, "")
      return nil if s.blank? || !s.match?(/\d/)

      s =
        if s.match?(/\A-?\d{1,3}(\.\d{3})+(,\d+)?\z/) then s.delete(".").tr(",", ".")
        elsif s.match?(/\A-?\d{1,3}(,\d{3})+(\.\d+)?\z/) then s.delete(",")
        elsif s.count(",") == 1 && !s.include?(".") then s.tr(",", ".")
        else s
        end
      return nil unless s.match?(/\A-?\d+(\.\d+)?\z/)

      number = BigDecimal(s)
      number.frac.zero? ? number.to_i : number.to_f
    rescue ArgumentError
      nil
    end

    # AAAA-MM-DD, DD/MM/AAAA o DD-MM-AAAA (formato colombiano: día primero).
    def parse_date(value)
      case value
      when /\A(\d{4})-(\d{1,2})-(\d{1,2})/ then Date.new($1.to_i, $2.to_i, $3.to_i)
      when %r{\A(\d{1,2})[/\-.](\d{1,2})[/\-.](\d{4})\z} then Date.new($3.to_i, $2.to_i, $1.to_i)
      when %r{\A(\d{1,2})[/\-.](\d{1,2})[/\-.](\d{2})\z} then Date.new(2000 + $3.to_i, $2.to_i, $1.to_i)
      end
    rescue Date::Error
      nil
    end
  end
end
