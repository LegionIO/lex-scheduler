# frozen_string_literal: true

module Legion
  module Extensions
    module Scheduler
      module Data
        module Model
          class ScheduleOccurrence < Sequel::Model
            many_to_one :schedule
            many_to_one :task, class: '::Legion::Data::Model::Task'
          end
        end
      end
    end
  end
end
