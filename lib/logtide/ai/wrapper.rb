# frozen_string_literal: true

module Logtide
  module AI
    # The options of one wrapped client.
    Settings = Struct.new(:format, :capture_content, :conversation_id, :provider, :scope, :keep_client_telemetry,
                          keyword_init: true)

    # Added to the copy of a client. Every method of the gems' resources and
    # helpers sends through `request`.
    module ClientHook
      attr_accessor :logtide_settings

      attr_writer :logtide_quiet

      def request(req)
        exchange = Safe.run { Exchange.start(logtide_settings, req) } if logtide_settings
        return super unless exchange

        exchange.around { @logtide_quiet ? @logtide_quiet.request(req) : super(req) }
      end
    end

    # `anthropic` emits its own OpenTelemetry spans, which would count a call
    # twice: they are off while this SDK records. Requests go through a second
    # copy without a tracer; the helpers ask `open_telemetry_tracer`.
    module QuietHook
      def open_telemetry_tracer
        super unless Logtide.current_hub.client
      end
    end

    # `openai` 1.x copies a client with `new`: the copy is recorded too.
    module CopyHook
      def with_options(...)
        Wrapper.wrap(super, logtide_settings)
      end
    end

    # Makes a recording copy of a client. The original is not modified.
    module Wrapper
      module_function

      # The client itself when it is not one of the official gem's.
      def wrap(client, settings)
        name = settings.format::BASE_CLIENT
        return client unless Object.const_defined?(name) && client.is_a?(Object.const_get(name))

        Safe.run { copy(client, settings) } || client
      end

      def copy(client, settings)
        copy = client.clone(freeze: false)
        rebind_resources(copy)
        quiet = (silenced(client) unless settings.keep_client_telemetry)
        copy.extend(ClientHook)
        if quiet
          copy.extend(QuietHook)
          copy.logtide_quiet = quiet
        end
        copy.extend(CopyHook) if copy.respond_to?(:with_options)
        copy.logtide_settings = settings
        follow_helpers(copy, settings)
        copy
      end

      # The client without its tracer, or nil when it has none.
      def silenced(client)
        return nil unless client.instance_variable_get(:@tracer)

        quiet = client.clone(freeze: false)
        quiet.logtide_settings = nil if quiet.is_a?(ClientHook)
        quiet.instance_variable_set(:@tracer, nil)
        quiet
      end

      # Resources hold the client that made them: the copy needs its own.
      def rebind_resources(copy)
        copy.instance_variables.each do |name|
          resource = copy.instance_variable_get(name)
          next unless resource.class.name.to_s.include?("::Resources::")

          copy.instance_variable_set(name, resource.class.new(client: copy))
        end
      end

      def follow_helpers(copy, settings)
        if settings.format == OpenAIFormat
          Safe.run { copy.chat.completions.extend(Lazy::StreamResource) }
          Safe.run { copy.responses.extend(Lazy::StreamResource) }
        else
          Safe.run do
            messages = copy.beta.messages
            messages.extend(Lazy::BetaMessages)
            messages.logtide_scope = settings.scope
          end
        end
      end
    end
  end
end
