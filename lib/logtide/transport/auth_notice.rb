# frozen_string_literal: true

module Logtide
  module Transport
    # A refused key is worth saying once, however many requests it refuses.
    class AuthNotice
      def initialize
        @said = false
      end

      # True the first time it is asked.
      def first?
        return false if @said

        @said = true
      end
    end
  end
end
