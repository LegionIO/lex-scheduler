# frozen_string_literal: true

Sequel.migration do
  # A development version of 007 added only context and misfire_policy. Its
  # version counter is identical to the released 007, so inspect the schema.
  up do
    columns = schema(:schedules).map(&:first)
    alter_table(:schedules) do
      add_column :lock_version, Integer, null: false, default: 0 unless columns.include?(:lock_version)
      add_column :definition_version, Integer, null: false, default: 1 unless columns.include?(:definition_version)
      add_column :interval_basis, String unless columns.include?(:interval_basis)
      add_column :overlap_policy, String unless columns.include?(:overlap_policy)
    end

    next if table_exists?(:schedule_occurrences)

    create_table(:schedule_occurrences) do
      primary_key :id
      foreign_key :schedule_id, :schedules, null: false
      String :occurrence_key, null: false, unique: true
      DateTime :scheduled_at, null: false
      foreign_key :task_id, :tasks
      DateTime :recorded_at, null: false
      DateTime :delivered_at
      DateTime :completed_at
      String :status, null: false
      index %i[schedule_id scheduled_at]
    end
  end

  # Both paths already match the released schema at version 007.
  down { nil }
end
