# frozen_string_literal: true

module Logtide
  module Transport
    # A bounded FIFO buffer (spec 002 section 5). When full it rejects the new
    # entry (drop-newest); the caller records the drop. Thread-safe.
    class Buffer
      def initialize(max_size:)
        @max_size = max_size
        @entries = []
        @mutex = Mutex.new
      end

      # Returns false when the buffer is full and the entry was dropped.
      def push(entry)
        @mutex.synchronize do
          return false if @entries.size >= @max_size

          @entries << entry
          true
        end
      end

      def drain(limit)
        @mutex.synchronize { @entries.shift(limit) }
      end

      def size
        @mutex.synchronize { @entries.size }
      end

      def empty?
        @mutex.synchronize { @entries.empty? }
      end
    end
  end
end
