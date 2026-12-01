# frozen_string_literal: true

module LocalConfigMap
  def self.startup_options(configurations)
    options = {bool: {}, int: {}, float: {}, array: {}, hash: {}}
    types = {"boolean" => :bool, "int" => :int, "decimal" => :float, "array" => :array}

    configurations.each do |name, definitions|
      next unless definitions.size == 1

      definition = definitions.first
      type = types[definition["type"]]
      if definition["type"] == "map" && ["ruby", "ruby_tags"].include?(definition.dig("parse", "mapSyntax"))
        type = :hash
      end
      next unless type
      next if definition.values_at("allowed", "transform", "sensitive", "deprecations").any?

      programmatic_name = definition["configurationNames"]&.first
      next if type == :float && programmatic_name.nil?

      options.fetch(type)[name] = programmatic_name
    end

    options.transform_values { |names| names.sort.to_h }
  end
end
