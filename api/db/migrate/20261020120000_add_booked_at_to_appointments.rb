# frozen_string_literal: true

# Cuándo se agendó (o se reprogramó por última vez) la cita. Los recordatorios
# al cliente se omiten si la cita se agendó con menos anticipación que el
# recordatorio; con created_at, una cita reprogramada para dentro de pocas horas
# recibía de golpe el recordatorio de 24 h y el de 1 h.
class AddBookedAtToAppointments < ActiveRecord::Migration[8.1]
  def up
    add_column :appointments, :booked_at, :datetime,
               comment: "cuándo se agendó o reprogramó (recordatorios con menos anticipación se omiten)"
    execute "UPDATE appointments SET booked_at = created_at WHERE booked_at IS NULL"
  end

  def down
    remove_column :appointments, :booked_at
  end
end
