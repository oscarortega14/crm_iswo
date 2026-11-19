# frozen_string_literal: true

# Caso de regresión del asistente IA creado desde la cola «Por revisar»
# (RFC-001 v2 del asistente §17: todo error corregido se agrega como caso de
# regresión antes de cerrarse). AiAgent::Evaluation lo corre junto con los de
# config/ai_agent/eval_cases.yml.
class AiAgentEvalCase < ApplicationRecord
  include TenantScoped

  # Expectativas que se pueden definir desde la pantalla (subconjunto del YAML).
  EXPECT_KEYS = %w[status includes_any excludes tools no_tools].freeze
  MAX_MESSAGES = 12

  belongs_to :tenant
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :source_run, class_name: "AiAgentRun", optional: true

  validates :name, presence: true, length: { maximum: 80 }, uniqueness: { scope: :tenant_id }
  validate :messages_end_with_client
  validate :expect_something

  scope :recent, -> { order(created_at: :desc) }

  # Mismo formato que un caso del YAML.
  def to_eval_case
    { "name" => name, "category" => "regresion", "consent" => consent, "messages" => messages, "expect" => expect }
  end

  private

  def messages_end_with_client
    list = Array(messages)
    return if list.any? && list.size <= MAX_MESSAGES && list.last["role"] == "user" &&
              list.all? { |m| %w[user assistant].include?(m["role"]) && m["content"].present? }

    errors.add(:messages, "debe terminar con un mensaje del cliente")
  end

  def expect_something
    errors.add(:expect, "define al menos qué debe pasar") if (expect || {}).compact_blank.empty?
  end
end
