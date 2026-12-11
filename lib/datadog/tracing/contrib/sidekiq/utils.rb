# frozen_string_literal: true

require "yaml"

require_relative "../../../core"
require_relative "ext"

module Datadog
  module Tracing
    module Contrib
      module Sidekiq
        # Common functionality used by both client-side and server-side tracers.
        module Utils
          protected

          # If class is wrapping something else, the interesting resource info
          # is the underlying, wrapped class, and not the wrapper. This is
          # primarily to support `ActiveJob`.
          def job_resource(job)
            if job["wrapped"]
              job["wrapped"].to_s
            elsif job["class"] == "Sidekiq::Extensions::DelayedClass"
              delay_extension_class(job).to_s
            else
              job["class"].to_s
            end
          rescue => e
            Datadog.logger.debug { "Error retrieving Sidekiq job class name (jid:#{job["jid"]}): #{e.class}: #{e.message}" }

            job["class"].to_s
          end

          # Job arguments as the application sees them. ActiveJob serializes
          # its own payload (job class, ids, locale, ...) into the single
          # Sidekiq argument, which is noise when reported as job arguments,
          # so for the known wrappers only the real arguments are returned.
          # This mirrors what the Sidekiq Web UI displays.
          def job_args(job)
            args = job["args"]
            return args unless job["wrapped"]

            payload = args.first if args.is_a?(Array)
            return args unless payload.is_a?(Hash) && payload["arguments"].is_a?(Array)

            wrapped_args = payload["arguments"]

            case job["wrapped"].to_s
            when "ActionMailer::DeliveryJob"
              # Drop the mailer class, the mailer method and the delivery method.
              wrapped_args.drop(3)
            when "ActionMailer::MailDeliveryJob"
              # The fourth argument holds the method args, plus the mailer params
              # for a parameterized mailer and the keyword args when it has any.
              mail = wrapped_args[3]
              if mail.is_a?(Hash)
                mail_args = mail["args"].is_a?(Array) ? mail["args"] : []
                unwrapped = mail.key?("params") ? [mail["params"], mail_args] : mail_args.dup
                unwrapped << mail["kwargs"] unless mail["kwargs"].nil?
                unwrapped
              else
                wrapped_args.drop(3)
              end
            else
              wrapped_args
            end
          rescue => e
            Datadog.logger.debug { "Error unwrapping Sidekiq job arguments (jid:#{job["jid"]}): #{e.class}: #{e.message}" }

            job["args"]
          end

          def delay_extension_class(job)
            clazz, method = YAML.parse(job["args"].first).children.first.children

            method = method.value[1..-1] # Remove leading `:` from method symbol

            "#{clazz.value}.#{method}"
          end
        end
      end
    end
  end
end
