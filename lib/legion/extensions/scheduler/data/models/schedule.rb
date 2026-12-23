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
          end
        end
      end
    end
  end
end
