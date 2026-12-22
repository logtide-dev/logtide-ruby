# frozen_string_literal: true

module Logtide
  module Transport
    # Serialised entries waiting to be sent, bounded by count and bytes. Entries
    # leave oldest first; batches to send again stay at the front with the same
    # contents. When full the oldest go. Not thread-safe: the Batcher guards it.
    class Buffer
      # What happened to one batch as first taken, shared by its halves.
      Origin = Struct.new(:entries_taken, :splits, :accepted, :refused)

      Batch = Struct.new(:items, :attempts, :origin, :unchecked) do
        def size = items.size
      end

      attr_reader :size, :bytes

      def initialize(max_size:, max_bytes:)
        @max_size = max_size
        @max_bytes = max_bytes
        clear
      end

      # Returns how many entries were dropped to make room.
      def push(entry)
        @fresh << entry
        @size += 1
        @bytes += entry.bytesize
        trim
      end

      # Puts batches back at the front, in the order given.
      def requeue(*batches)
        @waiting.unshift(*batches)
        batches.each do |batch|
          @size += batch.size
          @bytes += batch.items.sum(&:bytesize)
        end
        trim
      end

      # The next batch: one waiting to be sent again, else the oldest entries
      # that fit (always at least one).
      def take(max_count, max_bytes)
        batch = @waiting.shift || fresh(cut(max_count, max_bytes))
        @size -= batch.size
        @bytes -= batch.items.sum(&:bytesize)
        batch
      end

      def retrying?
        !@waiting.empty?
      end

      def empty?
        @size.zero?
      end

      # Returns how many entries there were.
      def clear
        dropped = @size.to_i
        @waiting = []
        @fresh = []
        @size = 0
        @bytes = 0
        dropped
      end

      private

      def fresh(items)
        Batch.new(items, 0, Origin.new(items.size, 0, false, false), false)
      end

      def cut(max_count, max_bytes)
        count = 0
        total = 0
        while count < max_count && count < @fresh.size
          total += @fresh[count].bytesize + 1 # and its comma
          break if total > max_bytes && count.positive?

          count += 1
        end
        @fresh.shift(count)
      end

      def trim
        dropped = 0
        while !empty? && (@size > @max_size || @bytes > @max_bytes)
          @bytes -= oldest.bytesize
          @size -= 1
          dropped += 1
        end
        dropped
      end

      def oldest
        batch = @waiting.first
        return @fresh.shift unless batch

        entry = batch.items.shift
        @waiting.shift if batch.items.empty?
        entry
      end
    end
  end
end
