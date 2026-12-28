# frozen_string_literal: true

module Legion
  module Extensions
    module Scheduler
      module Data
        module Model
          class ScheduleCollectorRecovery < Sequel::Model
            many_to_one :schedule
          end
        end
      end
    end
  end
end
