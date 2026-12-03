# frozen_string_literal: true

module Contacts
  # ==========================================================================
  # Contacts::Merger — une dos contactos duplicados en uno solo.
  # ==========================================================================
  # `survivor` se conserva (el existente); `absorbed` le entrega todo y queda
  # eliminado (soft-delete). Lo usan DuplicateFlags::Merge (cuando las
  # oportunidades fusionadas pertenecen a contactos distintos) y
  # ContactsController#merge («Fusionar» en /contacts).
  #
  # - Datos: el sobreviviente conserva los suyos; solo se completan los vacíos
  #   (correo, celular, documento, empresa, cargo, ciudad, país, dueño). El
  #   nombre provisional de WhatsApp («Contacto 1234») se reemplaza por el real.
  # - No se pierde nada: lo del absorbido que choca con un dato distinto del
  #   sobreviviente (otro nombre, correo, celular, documento, empresa…, y los
  #   campos personalizados) queda en `merged_data` (cifrado), junto con lo que
  #   el absorbido ya traía de fusiones anteriores.
  # - Notas: se suman. Campos personalizados: gana el sobreviviente.
  # - WhatsApp: se conserva el opt-in más antiguo; un opt-out de cualquiera se
  #   respeta (privacidad).
  # - Orígenes: unión de los de ambos (landing, importación, WhatsApp, manual…).
  # - Se mueven oportunidades (incluidas las cerradas), mensajes de WhatsApp,
  #   formularios de landing, destinatarios de campañas (WhatsApp y correo) y
  #   notificaciones, conversaciones del asistente IA y los contactos que el
  #   absorbido había referido. Una baja de correos del absorbido se respeta.
  # ==========================================================================
  class Merger
    FILLABLE = %i[email phone_e164 document_id company_name job_title city country owner_user_id].freeze
    # Campo del contacto → clave en merged_data["fields"] cuando ambos tienen
    # valor y no coinciden.
    CONFLICT_FIELDS = {
      email: "email", phone_e164: "phone", document_id: "document_id", company_name: "company",
      job_title: "job_title", city: "city", country: "country"
    }.freeze
    WHATSAPP_PLACEHOLDER = "Contacto"

    Result = Struct.new(:survivor, :absorbed, :moved, keyword_init: true)

    def self.call(...)
      new(...).call
    end

    def initialize(survivor:, absorbed:, performed_by: nil)
      raise ArgumentError, "no se puede fusionar un contacto consigo mismo" if survivor.id == absorbed.id
      raise ArgumentError, "los contactos deben ser del mismo tenant" if survivor.tenant_id != absorbed.tenant_id

      @survivor     = survivor
      @absorbed     = absorbed
      @performed_by = performed_by
    end

    def call
      moved = {}
      ActiveRecord::Base.transaction do
        merge_attributes!
        moved = move_records!
        @absorbed.discard
        audit!(moved)
      end
      Result.new(survivor: @survivor.reload, absorbed: @absorbed.reload, moved: moved)
    end

    private

    def merge_attributes!
      leftover = leftover_entry

      FILLABLE.each do |field|
        next if @survivor.public_send(field).present?

        value = @absorbed.public_send(field)
        @survivor.public_send("#{field}=", value) if value.present?
      end

      if placeholder_name?(@survivor) && !placeholder_name?(@absorbed)
        @survivor.first_name = @absorbed.first_name
        @survivor.last_name  = @absorbed.last_name
      end

      @survivor.notes = [ @survivor.notes, @absorbed.notes ].map(&:presence).compact.uniq.join("\n\n").presence
      @survivor.custom_fields = (@absorbed.custom_fields || {}).merge(@survivor.custom_fields || {})
      merge_whatsapp_consent!
      @survivor.origins = merged_origins
      # Si uno había referido al otro, quedaría referido a sí mismo.
      @survivor.referred_by_contact_id = nil if @survivor.referred_by_contact_id == @absorbed.id
      if @survivor.referred_by_contact_id.blank? && @absorbed.referred_by_contact_id != @survivor.id
        @survivor.referred_by_contact_id = @absorbed.referred_by_contact_id
      end
      merged = @survivor.merged_data_safe + @absorbed.merged_data_safe
      merged << leftover if leftover
      @survivor.merged_data = merged if merged.any?
      @survivor.save!
    end

    # Lo del absorbido que no cabe en el sobreviviente porque este ya tiene
    # otro valor. nil si no hay nada distinto que guardar.
    def leftover_entry
      fields = CONFLICT_FIELDS.each_with_object({}) do |(attr, key), h|
        mine   = read(@survivor, attr)
        theirs = read(@absorbed, attr)
        h[key] = theirs if mine.present? && theirs.present? && !same_value?(attr, mine, theirs)
      end

      name = full_name(@absorbed)
      if name.present? && !placeholder_name?(@absorbed) && !placeholder_name?(@survivor) &&
         !same_value?(:name, full_name(@survivor), name)
        fields["name"] = name
      end

      if @survivor.owner_user_id.present? && @absorbed.owner_user_id.present? &&
         @survivor.owner_user_id != @absorbed.owner_user_id
        fields["owner"] = @absorbed.owner_user&.name
      end

      mine_cf = @survivor.custom_fields || {}
      custom = (@absorbed.custom_fields || {}).select do |key, value|
        value.present? && mine_cf[key].present? && mine_cf[key].to_s.strip != value.to_s.strip
      end

      fields.compact!
      return nil if fields.empty? && custom.empty?

      {
        "contact_id"    => @absorbed.id,
        "name"          => @absorbed.display_name,
        "merged_at"     => Time.current.utc.iso8601,
        "merged_by"     => @performed_by&.name,
        "fields"        => fields,
        "custom_fields" => custom
      }.compact
    end

    def read(contact, attr)
      case attr
      when :phone_e164  then contact.phone_e164_safe
      when :document_id then contact.document_id_safe
      else contact.public_send(attr)
      end
    end

    def same_value?(attr, a, b)
      case attr
      when :phone_e164
        Contact.normalize_phone_digits(a) == Contact.normalize_phone_digits(b) || a.to_s == b.to_s
      when :document_id
        a.to_s.gsub(/[.\s-]/, "").casecmp?(b.to_s.gsub(/[.\s-]/, ""))
      else
        a.to_s.squish.casecmp?(b.to_s.squish)
      end
    end

    def full_name(contact)
      [ contact.first_name, contact.last_name ].compact_blank.join(" ").squish
    end

    # Nombre provisional que pone el webhook de WhatsApp a quien escribe sin
    # estar en el CRM («Contacto» + últimos dígitos).
    def placeholder_name?(contact)
      contact.first_name.blank? || (contact.first_name == WHATSAPP_PLACEHOLDER && contact.source_kind == "whatsapp")
    end

    def merge_whatsapp_consent!
      if @absorbed.whatsapp_opt_in_at.present? &&
         (@survivor.whatsapp_opt_in_at.blank? || @absorbed.whatsapp_opt_in_at < @survivor.whatsapp_opt_in_at)
        @survivor.whatsapp_opt_in_at     = @absorbed.whatsapp_opt_in_at
        @survivor.whatsapp_opt_in_source = @absorbed.whatsapp_opt_in_source
      end
      merge_email_opt_out!
      merge_data_consent!
      return unless @absorbed.respond_to?(:whatsapp_opt_out_at) && @absorbed.whatsapp_opt_out_at.present?

      @survivor.whatsapp_opt_out_at ||= @absorbed.whatsapp_opt_out_at
    end

    # La autorización de datos (Ley 1581) más antigua de los dos.
    def merge_data_consent!
      return if @absorbed.data_consent_at.blank?
      return if @survivor.data_consent_at.present? && @survivor.data_consent_at <= @absorbed.data_consent_at

      @survivor.data_consent_at     = @absorbed.data_consent_at
      @survivor.data_consent_source = @absorbed.data_consent_source
    end

    # Una baja de correos de cualquiera se respeta si comparten el mismo correo.
    def merge_email_opt_out!
      return if @absorbed.email_opt_out_at.blank? || @survivor.email_opt_out_at.present?
      return unless @survivor.email.blank? || @survivor.email.casecmp?(@absorbed.email.to_s)

      @survivor.email_opt_out_at     = @absorbed.email_opt_out_at
      @survivor.email_opt_out_source = @absorbed.email_opt_out_source
    end

    def merged_origins
      (Array(@survivor.origins) + Array(@absorbed.origins))
        .uniq { |o| [ o["kind"], o["label"].to_s ] }
        .sort_by { |o| o["at"].to_s }
    end

    def move_records!
      id_from = @absorbed.id
      id_to   = @survivor.id
      moved = {
        opportunities:            Opportunity.where(contact_id: id_from).update_all(contact_id: id_to),
        whatsapp_messages:        WhatsappMessage.where(contact_id: id_from).update_all(contact_id: id_to),
        email_recipients:         move_email_recipients!,
        appointments:             Appointment.where(contact_id: id_from).update_all(contact_id: id_to),
        landing_form_submissions: LandingFormSubmission.where(contact_id: id_from).update_all(contact_id: id_to),
        ai_agent_runs:            AiAgentRun.where(contact_id: id_from).update_all(contact_id: id_to),
        referred_contacts:        Contact.where(referred_by_contact_id: id_from).where.not(id: id_to)
                                         .update_all(referred_by_contact_id: id_to),
        notifications:            Notification.where(resource_type: "Contact", resource_id: id_from)
                                              .update_all(resource_id: id_to)
      }
      moved[:campaign_recipients] = move_campaign_recipients!
      moved
    end

    # Un contacto solo puede estar una vez por campaña: si ambos estaban en la
    # misma, se conserva el registro del sobreviviente.
    def move_campaign_recipients!
      survivor_campaigns = WhatsappCampaignRecipient.where(contact_id: @survivor.id).pluck(:whatsapp_campaign_id)
      absorbed = WhatsappCampaignRecipient.where(contact_id: @absorbed.id)
      absorbed.where(whatsapp_campaign_id: survivor_campaigns).delete_all
      absorbed.update_all(contact_id: @survivor.id)
    end

    def move_email_recipients!
      survivor_campaigns = EmailCampaignRecipient.where(contact_id: @survivor.id).pluck(:email_campaign_id)
      absorbed = EmailCampaignRecipient.where(contact_id: @absorbed.id)
      absorbed.where(email_campaign_id: survivor_campaigns).delete_all
      absorbed.update_all(contact_id: @survivor.id)
    end

    def audit!(moved)
      AuditLogger.record!(
        tenant:      @survivor.tenant,
        user:        @performed_by,
        action:      "contact.merge",
        entity_type: "Contact",
        entity_id:   @survivor.id,
        metadata:    { absorbed_contact_id: @absorbed.id, moved: moved }
      )
    end
  end
end
