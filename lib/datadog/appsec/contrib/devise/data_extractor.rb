# frozen_string_literal: true

require_relative "../../anonymizer"

module Datadog
  module AppSec
    module Contrib
      module Devise
        # Extracts user identification data from Devise resources.
        # Supports both regular and anonymized data extraction modes.
        class DataExtractor
          PRIORITY_ORDERED_ID_KEYS = [:id, "id", :uuid, "uuid"].freeze

          def initialize(mode:, login_key:)
            @mode = mode
            @login_key = login_key
            @devise_scopes = {}
          end

          def extract_id(object)
            return if object.nil?

            if object.respond_to?(:[])
              id = object[PRIORITY_ORDERED_ID_KEYS.find { |key| object[key] }]
              return if id.to_s.empty?

              scope = find_devise_scope(object)

              id = "#{scope}:#{id}" if id && scope
              return transform(id)
            end

            id = object.id if object.respond_to?(:id)
            id ||= object.uuid if object.respond_to?(:uuid)
            return if id.to_s.empty?

            scope = find_devise_scope(object)
            id = "#{scope}:#{id}" if id && scope

            transform(id)
          end

          def extract_login(resource)
            return if resource.nil? || @login_key.nil?
            return unless resource.respond_to?(@login_key)

            login = resource.public_send(@login_key)
            return if login.to_s.empty?

            transform(login)
          end

          def extract_login_from_params(params)
            return if params.nil? || @login_key.nil?

            login = params[@login_key] || params[@login_key.to_s]
            return if login.to_s.empty?

            transform(login)
          end

          private

          def find_devise_scope(object)
            return if ::Devise.mappings.count == 1

            @devise_scopes[object.class.name] ||= ::Devise.mappings
              .each_value.find { |mapping| mapping.class_name == object.class.name }&.name
          end

          def transform(value)
            return if value.nil?
            return value.to_s unless anonymize?

            Anonymizer.anonymize(value.to_s)
          end

          def anonymize?
            @mode == AppSec::Configuration::Settings::ANONYMIZATION_AUTO_USER_INSTRUMENTATION_MODE
          end
        end
      end
    end
  end
end
