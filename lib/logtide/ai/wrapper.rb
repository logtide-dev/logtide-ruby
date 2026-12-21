# frozen_string_literal: true

module Logtide
  module AI
    Settings = Struct.new(:format, :capture_content, :conversation_id, :provider, :scope)

    # Added to the copy of a client. Every method of the gems' resources and
    # helpers sends through `request`.
    module ClientHook
      attr_accessor :logtide_settings

      def request(req)
        exchange = Safe.run { Exchange.start(logtide_settings, req) }
        return super unless exchange

        exchange.around { super(req) }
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
        copy.extend(ClientHook)
        copy.extend(CopyHook) if copy.respond_to?(:with_options)
        copy.logtide_settings = settings
        follow_helpers(copy, settings)
        copy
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
