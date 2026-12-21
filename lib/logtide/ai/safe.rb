# frozen_string_literal: true

module Logtide
  module AI
    # Recording must never change the caller's call. Nothing is logged here: the
    # message of a failure could quote content.
    module Safe
      module_function

      def run
        yield
      rescue StandardError, SystemStackError
        nil
      end
    end
  end
end
