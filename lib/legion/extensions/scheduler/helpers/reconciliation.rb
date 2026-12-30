# frozen_string_literal: true

module Legion
  module Extensions
    module Scheduler
      module Helpers
        module Reconciliation
          DEFINITION_FIELDS = %i[name function_id cron interval payload context transformation task_ttl interval_basis overlap_policy misfire_policy].freeze
          SCOPE_FIELDS = %i[tenant_id principal_id principal_type originating_principal_id originating_principal_type worker_id
                            chain_id parent_id master_id relationship_id].freeze

          private

          def schedule_revision_conflict
            { success: false, changed: false, reason: :revision_conflict }
          end

          def schedule_reconciliation_input!(schedule_id:, definition:, expected_revision:, activate:, dry_run:)
            unless definition.is_a?(Hash) && [true, false].include?(activate) && [true, false].include?(dry_run)
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'definition must be a Hash and activate/dry_run must be booleans'
            end
            return if schedule_id.nil? && expected_revision.nil?
            return if schedule_id.is_a?(Integer) && schedule_id.positive? && expected_revision.is_a?(Integer) && expected_revision >= 0

            raise Legion::Extensions::Scheduler::InvalidSchedule, 'provide a positive schedule_id and nonnegative expected_revision, or explicit nil for both'
          end

          def schedule_reconciliation_definition(definition:)
            schedule_definition_fields!(definition: definition)
            proposed = DEFINITION_FIELDS.to_h { |key| [key, nil] }.merge(definition.transform_keys(&:to_sym))
            schedule_definition_values!(proposed: proposed)
            %i[payload context].each do |field|
              value = proposed[field]
              unless value.nil? || value.is_a?(String) || value.is_a?(Hash)
                raise Legion::Extensions::Scheduler::InvalidSchedule, "schedule #{field} must be an object or JSON object"
              end

              value = schedule_json_hash(value: value, field: field) unless value.is_a?(Hash)
              proposed[field] = json_dump(value)
            end
            policy = schedule_policy(schedule: proposed)
            parsed = schedule_parse(schedule: proposed)
            if policy[:basis] == 'completed' && !parsed.is_a?(Numeric)
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'completed intervals require a duration'
            end

            schedule_envelope(function_id: proposed[:function_id], transformation: proposed[:transformation], expiration: proposed[:task_ttl],
                              **schedule_inputs(schedule: proposed))
            proposed
          end

          def schedule_definition_fields!(definition:)
            unless definition.keys.all? { |key| (key.is_a?(Symbol) || key.is_a?(String)) && DEFINITION_FIELDS.include?(key.to_sym) } &&
                   definition.keys.map(&:to_sym).uniq.size == definition.size
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'definition contains unsupported or duplicate fields'
            end
          end

          def schedule_definition_values!(proposed:)
            unless proposed[:name].is_a?(String) && !proposed[:name].strip.empty? && proposed[:function_id].is_a?(Integer) && proposed[:function_id].positive?
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'name and a positive registered function_id are required'
            end
            unless proposed[:task_ttl].nil? || (proposed[:task_ttl].is_a?(Integer) && proposed[:task_ttl] >= 0)
              raise Legion::Extensions::Scheduler::InvalidSchedule, 'task_ttl must be a nonnegative Integer'
            end
            return if proposed[:transformation].nil? || proposed[:transformation].is_a?(String)

            raise Legion::Extensions::Scheduler::InvalidSchedule, 'stored transformation must be a String'
          end

          def schedule_reconciliation_conflict?(prior:, proposed:, schedule_id:, expected_revision:)
            return true if !schedule_id.nil? && (!prior || prior[:lock_version] != expected_revision)
            return true if prior && schedule_reconciliation_scope(schedule: prior) != schedule_reconciliation_scope(schedule: proposed)

            schedule_name_conflict?(schedule: proposed, schedule_id: schedule_id)
          end

          def schedule_preview_definition(prior:, proposed:, activate:)
            changed = prior.nil? || schedule_saved_definition(schedule: prior) != schedule_saved_definition(schedule: proposed) || prior[:active] != activate
            revision = prior && prior[:lock_version]
            increment = changed ? 1 : 0
            next_revision = prior ? revision + increment : 0
            { success: true, changed: changed, dry_run: true, schedule_id: prior && prior[:id], current_revision: revision,
              proposed_revision: next_revision, definition: schedule_saved_definition(schedule: proposed) }
          end

          def schedule_saved_definition(schedule:)
            DEFINITION_FIELDS.to_h do |field|
              value = schedule[field]
              value = schedule_json_hash(value: value, field: field) if %i[payload context].include?(field)
              [field, value]
            end
          end

          def schedule_reconciliation_scope(schedule:)
            schedule_json_hash(value: schedule[:context], field: :context).values_at(*SCOPE_FIELDS)
          end

          def schedule_name_conflict?(schedule:, schedule_id:)
            scope = schedule_reconciliation_scope(schedule: schedule)
            models_class::Schedule.where(name: schedule[:name]).exclude(id: schedule_id).any? do |other|
              schedule_reconciliation_scope(schedule: other.values) == scope
            end
          end

          def schedule_apply_definition(prior:, proposed:, activate:)
            raise ArgumentError, 'scheduler and task storage must share a database' unless models_class::Schedule.db.equal?(data_connection)

            options = data_connection.database_type == :sqlite ? { mode: :immediate } : { isolation: :serializable }
            data_connection.transaction(**options) do
              row = models_class::Schedule.where(id: prior[:id]).for_update.first if prior
              next schedule_revision_conflict if prior && (!row || row.values.slice(*DEFINITION_FIELDS, :active, :lock_version, :definition_version) !=
                prior.slice(*DEFINITION_FIELDS, :active, :lock_version, :definition_version))
              next schedule_revision_conflict if schedule_name_conflict?(schedule: proposed, schedule_id: prior && prior[:id])

              definition_changed = row.nil? || schedule_saved_definition(schedule: row.values) != schedule_saved_definition(schedule: proposed)
              changed = definition_changed || row[:active] != activate
              if row.nil?
                row = models_class::Schedule.create(proposed.merge(active: activate, lock_version: 0, definition_version: 1))
              elsif changed
                row.update(proposed.merge(active: activate, lock_version: row[:lock_version] + 1,
                                          definition_version: row[:definition_version] + (definition_changed ? 1 : 0)))
              end
              { success: true, changed: changed, dry_run: false, schedule_id: row.id, current_revision: row[:lock_version],
                definition_version: row[:definition_version], active: row[:active] }
            end
          end
        end
      end
    end
  end
end
