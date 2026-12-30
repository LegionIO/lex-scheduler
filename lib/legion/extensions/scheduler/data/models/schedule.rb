# frozen_string_literal: true

module Legion
  module Extensions
    module Scheduler
      module Data
        module Model
          class Schedule < Sequel::Model
            one_to_many :schedule_logs
            one_to_many :schedule_occurrences
            many_to_one :function, class: '::Legion::Data::Model::Function'

            # API and MCP submit a positional attributes hash without a name.
            # Sequel's direct insert skips validation and creation callbacks.
            def self.insert(*values, &)
              if values.one? && values.first.is_a?(Hash) && !values.first.key?(:name) && !values.first.key?('name')
                values = [values.first.merge(name: "Function #{values.first[:function_id]}")]
              end
              super
            end

            # API and MCP use the standard Sequel update(hash) signature and
            # send only the fields being changed. A new cadence replaces the old one.
            def update(attributes)
              changes = attributes.transform_keys(&:to_sym)
              changes[:interval] = nil if !changes[:cron].to_s.strip.empty? && !changes.key?(:interval)
              changes[:cron] = nil if changes[:interval] && !changes.key?(:cron)
              super(changes)
            end

            def before_update
              self[:definition_version] += 1 if changed_columns.intersect?(%i[cron interval]) && !changed_columns.include?(:definition_version)
              super
            end
          end
        end
      end
    end
  end
end
