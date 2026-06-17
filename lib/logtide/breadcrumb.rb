# frozen_string_literal: true

require "time"

module Logtide
  # A breadcrumb: a small structured event in the trail leading up to an entry
  # (spec 003 section 5).
  class Breadcrumb
    TYPES = %w[http navigation ui console query error custom].freeze

    def initialize(type: "custom", category: nil, message: nil, data: nil,
                   level: "info", timestamp: nil)
      @type = type
      @category = category
      @message = message
      @data = data
      @level = level.to_s
      @timestamp = timestamp || Time.now.utc
    end

    def to_h
      result = {
        "type" => @type,
        "level" => @level,
        "timestamp" => @timestamp.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
      }
      result["category"] = @category if @category
      result["message"] = @message if @message
      result["data"] = @data if @data
      result
    end
  end

  # A ring buffer of breadcrumbs, oldest first, capped at max_breadcrumbs
  # (spec 004 section 4).
  class BreadcrumbBuffer
    def initialize(max_breadcrumbs)
      @max = max_breadcrumbs
      @crumbs = []
    end

    def add(crumb)
      @crumbs << crumb
      @crumbs.shift while @crumbs.size > @max
      crumb
    end

    def to_a
      @crumbs.dup
    end

    def clear
      @crumbs.clear
    end

    def empty?
      @crumbs.empty?
    end

    def initialize_copy(other)
      super
      @crumbs = other.to_a
    end
  end
end
