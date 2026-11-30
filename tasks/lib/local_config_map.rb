# frozen_string_literal: true

module LocalConfigMap
  def self.startup_options(configurations)
    options = {bool: {}, int: {}, array: {}, hash: {}}
    types = {"boolean" => :bool, "int" => :int, "array" => :array}

    configurations.each do |name, definitions|
      next unless definitions.size == 1

      definition = definitions.first
      type = types[definition["type"]]
      if definition["type"] == "map" && ["ruby", "ruby_tags"].include?(definition.dig("parse", "mapSyntax"))
        type = :hash
      end
      next unless type
      next if definition.values_at("allowed", "transform", "sensitive", "deprecations").any?

      options.fetch(type)[name] = definition["configurationNames"]&.first
    end

    options.transform_values { |names| names.sort.to_h }
  end
end
