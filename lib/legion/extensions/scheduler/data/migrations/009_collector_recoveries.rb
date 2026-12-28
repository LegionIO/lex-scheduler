# frozen_string_literal: true

Sequel.migration do
  change do
    # Retained independently of task/occurrence retention: never recycle an
    # admission when its original execution receipt is archived.
    create_table(:schedule_collector_recoveries) do
      primary_key :id
      Integer :task_id, null: false, unique: true
      Integer :schedule_id, null: false
      Integer :occurrence_id, null: false, unique: true
      String :original_task, text: true, null: false
      String :original_occurrence, text: true, null: false
      String :envelope, text: true, null: false
      String :status, null: false
      String :reply_mode, null: false
      String :publication_result, text: true
      DateTime :admitted_at, null: false
      DateTime :publication_started_at
      DateTime :published_at
      index :schedule_id
    end
  end
end
