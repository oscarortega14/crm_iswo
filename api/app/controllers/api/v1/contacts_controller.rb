# frozen_string_literal: true

module Api
  module V1
    # ========================================================================
    # ContactsController — CRUD + chequeo de duplicados + export async
    # ========================================================================
    class ContactsController < BaseController
      include ExportAuditable
      include ExportDownloadable

      before_action :set_contact, only: %i[show update destroy claim]

      # GET /api/v1/contacts/stats
      def stats
        authorize Contact, :index?
        payload = Contacts::Stats.new(user: current_user, tenant: current_tenant).call
        render json: { data: payload }, status: :ok
      end

      # GET /api/v1/contacts
      # ?segment=clients|prospects|hot_leads|stale — filtro por métrica rápida
      # ?whatsapp_consent=confirmed|opted_out|unconfirmed|none — ver Contact.filter_by_whatsapp_consent
      # ?opportunity_status=open|won|lost|none y ?pipeline_stage_id= — ver Contacts::OpportunityFilter
      def index
        scope = policy_scope(Contact).kept

        if params[:segment].present?
          scope = Contacts::Stats.apply_segment(
            scope,
            segment: params[:segment],
            user:    current_user,
            tenant:  current_tenant
          )
        end

        scope = scope.where(kind: params[:kind])               if params[:kind].present?
        scope = scope.where(owner_user_id: params[:owner_id])  if params[:owner_id].present?
        scope = scope.with_phone if params[:has_phone] == "true"
        if Contact::WHATSAPP_CONSENT_FILTERS.include?(params[:whatsapp_consent])
          scope = scope.filter_by_whatsapp_consent(params[:whatsapp_consent])
        end
        scope = Contacts::OpportunityFilter.apply(
          scope,
          user:     current_user,
          status:   params[:opportunity_status],
          stage_id: params[:pipeline_stage_id]
        )

        if (q = params[:q]).present?
          scope = Contacts::EncryptedSearch.apply(scope, q)
        end

        render_collection(
          scope.includes(:opportunities, :owner_user).order(updated_at: :desc),
          with:   ContactSerializer,
          params: { current_user: current_user }
        )
      end

      def show
        authorize @contact
        contact = policy_scope(Contact).kept
                  .includes(landing_form_submissions: :landing_page)
                  .find(@contact.id)
        render_resource(
          contact,
          with:   ContactSerializer,
          params: { current_user: current_user, include_landing_origins: true }
        )
      end

      def create
        authorize Contact
        @contact = current_tenant.contacts.new(contact_params.merge(owner_user: current_user))
        if @contact.save
          audit_contact!("contact.create", @contact)
          Contacts::ProspectOpportunityCreator.call(contact: @contact, actor: current_user)
          render_created(@contact, with: ContactSerializer, params: { current_user: current_user })
        else
          render_unprocessable(@contact)
        end
      end

      def update
        authorize @contact
        if @contact.update(contact_params)
          changed_keys = @contact.previous_changes.except("updated_at").keys
          audit_contact!("contact.update", @contact, changed_fields: changed_keys)
          opp_ids = Opportunities::TemperatureAutoClassifier.enqueue_for_contact!(
            contact:      @contact,
            source:       "auto_contact",
            user:         current_user,
            changed_keys: changed_keys,
            ip_address:   request.remote_ip,
            user_agent:   request.user_agent
          )
          payload = ContactSerializer.new(
            @contact,
            params: { current_user: current_user }
          ).serializable_hash
          if opp_ids.any?
            payload[:meta] = {
              temperature_classification: { queued: true, auto: true, opportunity_ids: opp_ids.map(&:to_s) }
            }
          end
          render json: payload, status: :ok
        else
          render_unprocessable(@contact)
        end
      end

      # POST /api/v1/contacts/:id/claim — "Tomar lead" desde la bandeja "sin asignar".
      def claim
        authorize @contact, :claim?
        @contact.update!(owner_user_id: current_user.id)
        audit_contact!("contact.claim", @contact)
        render_resource(@contact, with: ContactSerializer, params: { current_user: current_user })
      end

      # POST /api/v1/contacts/:id/erase_personal_data — supresión (Ley 1581).
      # Irreversible; también sirve para un contacto ya eliminado.
      def erase_personal_data
        @contact = policy_scope(Contact).find(params[:id])
        authorize @contact, :erase_personal_data?
        counts = Contacts::PersonalDataEraser.call(contact: @contact, actor: current_user,
                                                   ip_address: request.remote_ip, user_agent: request.user_agent)
        render json: { data: counts }, status: :ok
      end

      def destroy
        authorize @contact
        audit_contact!("contact.destroy", @contact)
        @contact.discard
        render_no_content
      end

      # DELETE /api/v1/contacts/bulk_destroy  — { ids: ["1","2",...] }
      def bulk_destroy
        authorize Contact, :destroy?
        ids = Array(params[:ids]).map(&:to_i).uniq.reject(&:zero?)
        return render json: { error: "bad_request", message: "ids requeridos" }, status: :bad_request if ids.blank?

        contacts = policy_scope(Contact).kept.where(id: ids)
        deleted  = contacts.count
        contacts.each { |c| audit_contact!("contact.destroy", c) }
        contacts.discard_all
        render json: { data: { deleted: deleted } }, status: :ok
      end

      # POST /api/v1/contacts/backfill_whatsapp_opt_in?dry_run=true
      # Marca opt-in a contactos que ya escribieron por WhatsApp antes de que
      # existiera el gate de opt-in (WhatsappMessage#mark_contact_whatsapp_opt_in
      # ya lo hace automático para mensajes nuevos desde ahora en adelante).
      # dry_run=true solo cuenta, no persiste — para previsualizar el impacto.
      def backfill_whatsapp_opt_in
        authorize Contact, :destroy?

        scope = policy_scope(Contact).kept
                                      .where(whatsapp_opt_in_at: nil, whatsapp_opt_out_at: nil)
                                      .where(id: current_tenant.whatsapp_messages.inbound.select(:contact_id))

        count = scope.count
        unless ActiveModel::Type::Boolean.new.cast(params[:dry_run])
          scope.find_each { |c| c.mark_whatsapp_opt_in!(source: "reply_stop_in") }
        end

        render json: { data: { count: count, dry_run: ActiveModel::Type::Boolean.new.cast(params[:dry_run]) } },
               status: :ok
      end

      # POST /api/v1/contacts/bulk_whatsapp_opt_in — { ids: ["1","2",...] }
      # Opt-in manual: el admin/manager confirma que tiene consentimiento
      # verificado fuera del sistema (cliente existente, permiso presencial,
      # etc). Nunca se marca en bloque sin esta confirmación explícita.
      def bulk_whatsapp_opt_in
        authorize Contact, :bulk_whatsapp_opt_in?
        ids = Array(params[:ids]).map(&:to_i).uniq.reject(&:zero?)
        return render json: { error: "bad_request", message: "ids requeridos" }, status: :bad_request if ids.blank?

        # Los que dijeron "No" (opt-out) quedan fuera del opt-in en bloque: solo
        # un "Sí" del propio contacto los vuelve a habilitar.
        pending = policy_scope(Contact).kept.where(id: ids).where(whatsapp_opt_in_at: nil)
        contacts = pending.where(whatsapp_opt_out_at: nil)
        marked = contacts.count
        contacts.find_each do |c|
          c.mark_whatsapp_opt_in!(source: "manual")
          audit_contact!("contact.whatsapp_opt_in", c)
        end
        render json: { data: { marked: marked, skipped_opted_out: pending.count - marked } }, status: :ok
      end

      # POST /api/v1/contacts/bulk_whatsapp_opt_out — { ids: ["1","2",...] }
      # Registra a mano que el contacto NO autoriza WhatsApp (lo dijo por
      # teléfono, email, en persona…). Queda excluido de toda campaña.
      def bulk_whatsapp_opt_out
        authorize Contact, :bulk_whatsapp_opt_in?
        ids = Array(params[:ids]).map(&:to_i).uniq.reject(&:zero?)
        return render json: { error: "bad_request", message: "ids requeridos" }, status: :bad_request if ids.blank?

        contacts = policy_scope(Contact).kept.where(id: ids).where(whatsapp_opt_out_at: nil)
        marked = contacts.count
        contacts.find_each do |c|
          c.mark_whatsapp_opt_out!(source: "manual")
          audit_contact!("contact.whatsapp_opt_out", c)
        end
        render json: { data: { marked: marked } }, status: :ok
      end

      # GET /api/v1/contacts/origin_options — orígenes con su cantidad de contactos
      # (p. ej. «Excel: 2026-07-08 Expo Calidad Ecuador.xlsx»), para filtrar campañas.
      def origin_options
        authorize Contact, :origin_options?
        render json: { data: policy_scope(Contact).origin_options }
      end

      # POST /api/v1/contacts/bulk_email_opt_out — { ids: [...] }
      # Registra a mano que el contacto no quiere correos de campañas.
      def bulk_email_opt_out
        authorize Contact, :bulk_whatsapp_opt_in?
        ids = Array(params[:ids]).map(&:to_i).uniq.reject(&:zero?)
        return render json: { error: "bad_request", message: "ids requeridos" }, status: :bad_request if ids.blank?

        contacts = policy_scope(Contact).kept.where(id: ids, email_opt_out_at: nil)
        marked = contacts.count
        contacts.find_each do |c|
          c.mark_email_opt_out!(source: "manual")
          audit_contact!("contact.email_opt_out", c)
        end
        render json: { data: { marked: marked } }, status: :ok
      end

      # POST /api/v1/contacts/bulk_email_opt_in — { ids: [...] }
      # Deshace solo las bajas marcadas a mano: quien se dio de baja por el
      # enlace, rebotó o marcó spam no se reactiva desde el CRM.
      def bulk_email_opt_in
        authorize Contact, :bulk_whatsapp_opt_in?
        ids = Array(params[:ids]).map(&:to_i).uniq.reject(&:zero?)
        return render json: { error: "bad_request", message: "ids requeridos" }, status: :bad_request if ids.blank?

        opted_out = policy_scope(Contact).kept.where(id: ids).where.not(email_opt_out_at: nil)
        contacts  = opted_out.where(email_opt_out_source: "manual")
        total  = opted_out.count
        marked = contacts.count
        contacts.find_each do |c|
          c.clear_email_opt_out!
          audit_contact!("contact.email_opt_in", c)
        end
        render json: { data: { marked: marked, skipped: total - marked } }, status: :ok
      end

      MERGE_LIMIT = 20

      # POST /api/v1/contacts/merge — { survivor_id: "1", ids: ["1","2",...] }
      # Fusiona los contactos seleccionados en `survivor_id` con Contacts::Merger
      # (uno por uno, todo o nada): pasan sus oportunidades, mensajes, citas,
      # campañas…, y lo que choca con un dato distinto queda en merged_data.
      def merge
        authorize Contact, :merge?
        survivor_id = params[:survivor_id].to_i
        ids = (Array(params[:ids]).map(&:to_i) + [ survivor_id ]).uniq.reject(&:zero?)
        if survivor_id.zero? || ids.size < 2
          return render json: { error: "bad_request", message: "Selecciona al menos 2 contactos y cuál se conserva" },
                        status: :bad_request
        end
        if ids.size > MERGE_LIMIT
          return render json: { error: "bad_request", message: "Se pueden fusionar hasta #{MERGE_LIMIT} contactos a la vez" },
                        status: :bad_request
        end

        contacts = policy_scope(Contact).kept.where(id: ids).index_by(&:id)
        unless contacts.size == ids.size
          return render json: { error: "not_found", message: "Algún contacto ya no existe o fue fusionado" },
                        status: :not_found
        end

        survivor = contacts.delete(survivor_id)
        ActiveRecord::Base.transaction do
          contacts.each_value do |absorbed|
            survivor = Contacts::Merger.call(survivor: survivor, absorbed: absorbed, performed_by: current_user).survivor
          end
        end
        render_resource(survivor, with: ContactSerializer)
      end

      # GET /api/v1/contacts/check_duplicates?phone=...&email=...&full_name=...
      # Llamado desde el form del SPA mientras el consultor escribe.
      # Devuelve { data: { exists: bool, opportunity?: { id, contact_name, owner_name, created_at } } }
      def check_duplicates
        authorize Contact, :check_duplicates?

        matches = Opportunities::DuplicateDetector.new(
          phone:     params[:phone],
          email:     params[:email],
          full_name: params[:full_name]
        ).call

        if current_user.role_consultant?
          allowed_ids = policy_scope(Contact).pluck(:id).to_set
          matches = matches.select { |m| allowed_ids.include?(m.contact.id) }
        end

        if matches.empty?
          return render json: { data: { exists: false } }, status: :ok
        end

        contact = matches.first.contact
        opp     = contact.opportunities.kept.order(created_at: :desc).first

        payload = { exists: true }
        if opp
          payload[:opportunity] = {
            id:           opp.id,
            contact_name: opp.contact&.display_name || opp.title,
            owner_name:   opp.owner_user&.name || "Sin asignar",
            created_at:   opp.created_at
          }
        end

        render json: { data: payload }, status: :ok
      rescue ArgumentError => e
        render json: { error: "bad_request", message: e.message }, status: :bad_request
      end

      # GET /api/v1/contacts/import_template — plantilla Excel (.xlsx)
      def import_template
        authorize Contact, :create?

        require "caxlsx"

        package = Axlsx::Package.new
        add_import_contacts_sheet!(package) # primera hoja: es la que lee el importador
        add_import_instructions_sheet!(package)
        add_import_sources_sheet!(package)
        add_import_stages_sheet!(package)

        tmp = Tempfile.new(["plantilla_contactos", ".xlsx"], binmode: true)
        begin
          package.serialize(tmp.path)
          send_data File.binread(tmp.path),
                    filename: "plantilla_contactos.xlsx",
                    type:     "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                    disposition: "attachment"
        ensure
          tmp.close!
        end
      end

      # POST /api/v1/contacts/import_preview — multipart; no guarda nada.
      # Devuelve las columnas del archivo con ejemplos y a dónde sugiere llevarlas.
      def import_preview
        authorize Contact, :create?
        file = import_file_param or return

        render json: { data: spreadsheet_importer_for(file).preview }, status: :ok
      rescue Contacts::ImportFile::Error => e
        render json: { error: "invalid_file", message: e.message }, status: :unprocessable_content
      end

      # POST /api/v1/contacts/import — multipart (Excel .xlsx/.xls o CSV)
      # `mapping` (opcional, JSON): { "<índice de columna>": "<destino>" } elegido en la vista previa.
      def import
        authorize Contact, :create?
        file = import_file_param or return

        result = spreadsheet_importer_for(file, mapping: import_mapping_param).call

        audit_contact_import!(result, file.original_filename) if result.created_count.positive?

        render json: {
          data: {
            created_count:  result.created_count,
            skipped_count:  result.skipped_count,
            errors:         result.errors,
            warnings:       result.warnings,
            created_fields: result.created_fields
          }
        }, status: :ok
      end

      # GET /api/v1/contacts/export.csv | export.xlsx — RFC §6.7 (descarga directa)
      def export_download
        export_download_for("contacts")
      end

      # POST /api/v1/contacts/export — exportación asíncrona (grandes volúmenes)
      def export
        authorize Contact, :export?
        file_format = resolve_export_file_format
        filters     = normalize_export_filters_param
        export = current_tenant.exports.create!(
          user:     current_user,
          resource: "contacts",
          format:   file_format,
          filters:  filters
        )
        safe_enqueue_export_generation_job(export.id)
        record_export_audit!(resource: "contacts", format: file_format, filters: filters, sync: false)
        render_resource(export, with: ExportSerializer, status: :accepted)
      end

      private

      def set_contact
        @contact = policy_scope(Contact).kept.find(params[:id])
      end

      def audit_contact!(action, contact, extra = {})
        AuditLogger.record_entity!(
          tenant:       current_tenant,
          user:         current_user,
          action:       action,
          entity:       contact,
          metadata:     { name: contact.display_name }.merge(extra),
          ip_address:   request.remote_ip,
          user_agent:   request.user_agent
        )
      end

      # Ejemplos por título de columna (las columnas sin ejemplo quedan vacías).
      IMPORT_EXAMPLES = [
        { "Nombres" => "Laura", "Apellidos" => "Gómez Pérez", "Cédula o NIT" => "1020304050",
          "Cargo" => "Directora de Calidad", "Celular (con indicativo)" => "+573001234567",
          "Correo" => "laura.gomez@correo.com", "Empresa" => "Constructora Andina", "País" => "Colombia",
          "Ciudad" => "Bogotá", "Origen del lead" => "Feria ISO 2026", "Fecha de cierre" => "2026-12-15",
          "Etapa" => "", "Notas" => "Pidió propuesta para 2 sedes" },
        { "Nombres" => "Constructora Andina S.A.S.", "Cédula o NIT" => "900123456-7",
          "Celular (con indicativo)" => "+576014567890", "Correo" => "compras@andina.com.co", "País" => "Colombia",
          "Origen del lead" => "Referido" }
      ].freeze

      IMPORT_HELP = {
        "Nombres"                  => [ "Persona: su(s) nombre(s). Empresa sin persona de contacto: la razón social", "Sí" ],
        "Apellidos"                => [ "Persona: su(s) apellido(s). Empresa: déjalo vacío", "No" ],
        "Cédula o NIT"             => [ "Cédula → persona natural. NIT → empresa: con dígito de verificación (900123456-7) " \
                                        "o con «NIT» adelante. También sirve «CC 1020304050»", "Recomendado" ],
        "Cargo"                    => [ "Cargo de la persona en la empresa", "No" ],
        "Celular (con indicativo)" => [ "Con indicativo del país: +57 Colombia, +52 México, +51 Perú…", "Recomendado" ],
        "Correo"                   => [ "Correo electrónico", "Recomendado" ],
        "Empresa"                  => [ "Empresa donde trabaja la persona", "No" ],
        "País"                     => [ "Nombre (Colombia) o código (CO). Vacío: se toma del indicativo del celular", "No" ],
        "Ciudad"                   => [ "Ciudad", "No" ],
        "Origen del lead"          => [ "De dónde llegó: Feria, Referido, Facebook, Página web… (ver hoja «Fuentes»). " \
                                        "Si no existe se crea como fuente nueva", "Recomendado" ],
        "Fecha de cierre"          => [ "Fecha estimada de cierre del negocio: AAAA-MM-DD o DD/MM/AAAA", "No" ],
        "Etapa"                    => [ "Etapa del pipeline (ver hoja «Etapas»). Vacía: primera etapa", "No" ],
        "Notas"                    => [ "Cualquier observación", "No" ]
      }.freeze

      FIELD_TYPE_HELP = {
        "date" => "fecha AAAA-MM-DD o DD/MM/AAAA", "number" => "número", "currency" => "valor en pesos",
        "boolean" => "Sí o No", "text" => "texto"
      }.freeze

      def import_template_headers
        @import_template_headers ||= Contacts::SpreadsheetImporter.template_headers(current_tenant)
      end

      def import_custom_field_help
        TenantFieldDefinition.where(tenant: current_tenant).active.to_h do |d|
          kind = d.field_type == "select" ? "una de: #{Array(d.options).join(', ')}" : FIELD_TYPE_HELP.fetch(d.field_type, "texto")
          where = d.entity == "contact" ? "del contacto" : "de la oportunidad"
          [ d.label, [ "Campo propio #{where} (#{kind})", d.required? ? "Sí" : "No" ] ]
        end
      end

      # Hoja «Contactos»: cabeceras en español; Cédula/NIT y Celular con formato
      # texto (si no, Excel convierte «+573001234567» en 573001234567 y le quita
      # ceros/guiones al documento). Sin filas vacías: el importador las contaría
      # como «filas omitidas».
      def add_import_contacts_sheet!(package)
        styles = package.workbook.styles
        header = styles.add_style(b: true, fg_color: "FFFFFF", bg_color: "1E3A5F", alignment: { horizontal: :center })
        text   = styles.add_style(format_code: "@")
        headers = import_template_headers

        package.workbook.add_worksheet(name: "Contactos") do |sheet|
          sheet.add_row headers, style: header
          sheet.column_widths(*headers.map { |h| h.start_with?("Correo", "Notas") ? 30 : [ h.length + 6, 16 ].max })
          headers.each_with_index do |h, i|
            sheet.column_info[i].style = text if h.start_with?("Celular", "Cédula")
          end
          sheet.sheet_view.pane { |pane| pane.top_left_cell = "A2"; pane.state = :frozen; pane.y_split = 1 }
        end
      end

      def add_import_instructions_sheet!(package)
        bold = package.workbook.styles.add_style(b: true)
        headers = import_template_headers
        help = IMPORT_HELP.merge(import_custom_field_help)
        package.workbook.add_worksheet(name: "Instrucciones") do |sheet|
          sheet.add_row [ "Cómo llenar la hoja «Contactos»" ], style: bold
          sheet.add_row [ "Una fila por contacto. También puedes subir tu propia base: antes de importar " \
                          "verás a dónde va cada columna." ]
          sheet.add_row []
          sheet.add_row %w[Columna Qué escribir Obligatorio], style: bold
          headers.each { |h| sheet.add_row [ h, *help.fetch(h, [ "", "No" ]) ] }
          sheet.add_row []
          sheet.add_row [ "Ejemplo (una persona y una empresa):" ], style: bold
          sheet.add_row headers, style: bold
          IMPORT_EXAMPLES.each { |ex| sheet.add_row headers.map { |h| ex[h].to_s }, types: :string }
          sheet.column_widths 26, 90, 16
        end
      end

      # Hoja de referencia: fuentes de lead del tenant para la columna «Origen del lead».
      def add_import_sources_sheet!(package)
        names = current_tenant.lead_sources.active.order(:name).pluck(:name)
        return if names.empty?

        package.workbook.add_worksheet(name: "Fuentes") do |sheet|
          sheet.add_row [ "Fuentes de lead existentes (columna «Origen del lead»)" ]
          sheet.add_row [ "Escríbela igual (sin importar tildes ni mayúsculas). Una nueva se crea sola." ]
          names.each { |n| sheet.add_row [ n ] }
          sheet.column_widths 60
        end
      end

      # Hoja de referencia: valores válidos para la columna `stage` (pipeline por defecto).
      def add_import_stages_sheet!(package)
        pipeline = Contacts::SpreadsheetImporter.default_pipeline(current_tenant)
        return unless pipeline

        package.workbook.add_worksheet(name: "Etapas") do |sheet|
          sheet.add_row [ "Etapas válidas para la columna «Etapa» — pipeline «#{pipeline.name}»" ]
          sheet.add_row ["Vacía = primera etapa. No distingue mayúsculas ni tildes."]
          pipeline.pipeline_stages.where(discarded_at: nil).order(:position).each do |stage|
            label = if stage.closed_won? then "(cierre ganado)"
                    elsif stage.closed_lost? then "(cierre perdido)"
                    end
            sheet.add_row [stage.name, label].compact
          end
        end
      end

      def import_file_param
        file = params[:file]
        return file if file.respond_to?(:tempfile)

        render json: { error: "no_file", message: "Adjunta un archivo Excel (.xlsx) o CSV (.csv)" }, status: :bad_request
        nil
      end

      def spreadsheet_importer_for(file, mapping: nil)
        Contacts::SpreadsheetImporter.new(
          tenant:   current_tenant,
          user:     current_user,
          io:       file.tempfile,
          filename: file.original_filename,
          mapping:  mapping
        )
      end

      # Llega como texto JSON en el multipart (o como hash si el cliente manda JSON).
      def import_mapping_param
        raw = params[:mapping]
        hash =
          case raw
          when String then raw.present? ? JSON.parse(raw) : {}
          when ActionController::Parameters then raw.to_unsafe_h
          else {}
          end
        hash.is_a?(Hash) ? hash.to_h { |k, v| [ k.to_s.first(6), v.to_s.first(120) ] } : {}
      rescue JSON::ParserError
        {}
      end

      def audit_contact_import!(result, filename)
        AuditLogger.record!(
          tenant:       current_tenant,
          user:         current_user,
          action:       "contact.import",
          entity_type:  "Contact",
          metadata:     {
            filename:      filename,
            created_count: result.created_count,
            skipped_count: result.skipped_count,
            error_count:   result.errors.size,
            warning_count: result.warnings.size,
            created_fields: result.created_fields
          },
          ip_address:   request.remote_ip,
          user_agent:   request.user_agent
        )
      end

      def contact_params
        permitted = params.require(:contact).permit(
          :kind, :first_name, :last_name, :company, :position,
          :email, :phone_e164, :city, :country, :notes, :document_id,
          :owner_user_id, :source_kind, :source_label,
          custom_fields: {}
        )
        unless current_user.role_admin? || current_user.role_manager?
          permitted = permitted.except(:owner_user_id)
        end
        permitted[:company_name] = permitted.delete(:company) if permitted.key?(:company)
        permitted[:job_title] = permitted.delete(:position) if permitted.key?(:position)
        permitted
      end
    end
  end
end
