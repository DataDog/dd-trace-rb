# frozen_string_literal: true

require_relative "stable_config"
require_relative "../utils/safe_dup"

module Datadog
  module Core
    module Configuration
      # Represents an instance of an integration configuration option
      # @public_api
      class Option
        # @!attribute [r] definition
        #   The definition object that matches this option.
        #   @return [Configuration::OptionDefinition]
        # @!attribute [r] precedence_set
        #   When this option was last set, what was the value precedence used?
        #   @return [Precedence::Value]
        attr_reader :definition, :precedence_set

        # Option setting precedence.
        module Precedence
          # Represents an Option precedence level.
          # Each precedence has a `numeric` value; higher values means higher precedence.
          # `name` is for inspection purposes only.

          class Value
            include Comparable

            attr_accessor :numeric, :name, :origin

            def initialize(numeric, name, origin)
              @numeric = numeric
              @name = name
              @origin = origin
            end

            def <=>(other)
              return nil unless other.is_a?(Value)

              numeric <=> other.numeric
            end
          end

          # Remote configuration provided through the Datadog app.
          REMOTE_CONFIGURATION = Value.new(5, :remote_configuration, "remote_config").freeze

          # Configuration provided in Ruby code, in this same process
          PROGRAMMATIC = Value.new(4, :programmatic, "code").freeze

          # Configuration provided by fleet managed stable config
          FLEET_STABLE = Value.new(3, :fleet_stable, "fleet_stable_config").freeze

          # Configuration provided via environment variable
          ENVIRONMENT = Value.new(2, :environment, "env_var").freeze

          # Configuration provided by local stable config file
          LOCAL_STABLE = Value.new(1, :local_stable, "local_stable_config").freeze

          # Configuration that comes from default values
          DEFAULT = Value.new(0, :default, "default").freeze

          # All precedences, sorted from highest to lowest
          LIST = [REMOTE_CONFIGURATION, PROGRAMMATIC, FLEET_STABLE, ENVIRONMENT, LOCAL_STABLE, DEFAULT].sort.reverse.freeze
        end

        def initialize(definition, context)
          @definition = definition
          @context = context
          @value = nil
          @is_set = false

          # One value is stored per precedence, to allow unsetting a higher
          # precedence value and falling back to a lower precedence one.
          @value_per_precedence = Hash.new(UNSET)

          # Lowest precedence, to allow for `#set` to always succeed for a brand new `Option` instance.
          @precedence_set = Precedence::DEFAULT
        end

        # Computes the name of the option with the settings path.
        # E.g. "tracing.rails.middleware_names" for the "middleware_names" option in the "tracing.rails" settings.
        # @return [String] the name of the option with the settings path
        def name_with_settings_path
          @name_with_settings_path ||= begin
            settings_path = @context.class.settings_path
            settings_path.nil? ? definition.name.to_s : "#{settings_path}.#{definition.name}"
          end
        end

        # Overrides the current value for this option if the `precedence` is equal or higher than
        # the previously set value.
        # The first call to `#set` will always store the value regardless of precedence.
        #
        # @param value [Object] the new value to be associated with this option
        # @param precedence [Precedence] from what precedence order this new value comes from
        def set(value, precedence: Precedence::PROGRAMMATIC)
          set_at_precedence(value, precedence, nil)
        end

        def unset(precedence)
          @value_per_precedence[precedence] = UNSET

          # If we are unsetting the currently active value, we have to restore
          # a lower precedence one...
          if precedence == @precedence_set
            # Find a lower precedence value that is already set.
            Precedence::LIST.each do |p|
              # DEV: This search can be optimized, but the list is small, and unset is
              # DEV: only called from direct user interaction in the Datadog UI.
              next unless p < precedence

              # Look for value that is set.
              # The hash `@value_per_precedence` has a custom default value of `UNSET`.
              if (value = @value_per_precedence[p]) != UNSET
                case value
                when StableConfigValue
                  internal_set(value.value, p, value.config_id)
                else
                  internal_set(value, p)
                end
                return nil
              end
            end

            # If no value is left to fall back on, reset this option
            reset
          end

          # ... otherwise, we are either unsetting a higher precedence value that is not
          # yet set, thus there's nothing to do; or we are unsetting a lower precedence
          # value, which also does not change the current value.
        end

        def get
          unless @is_set
            # Ensures that both the default value and the environment value are set.
            # This approach handles scenarios where an environment value is unset
            # by falling back to the default value consistently.
            set_default_value
            set_environment_values
          end

          @value
        end

        def reset
          @value = if definition.resetter
            # Don't change @is_set to false; custom resetters are
            # responsible for changing @value back to a good state.
            # Setting @is_set = false would cause a default to be applied.
            context_exec(@value, &definition.resetter)
          else
            @is_set = false
            nil
          end

          # Reset back to the lowest precedence, to allow all `set`s to succeed right after a reset.
          @precedence_set = Precedence::DEFAULT
          # Reset all stored values
          @value_per_precedence = Hash.new(UNSET)
        end

        def default_value
          if definition.default.instance_of?(Proc)
            # Steep: https://github.com/soutaro/steep/issues/335
            context_eval(&definition.default) # steep:ignore BlockTypeMismatch
          else
            definition.default_proc || Core::Utils::SafeDup.frozen_or_dup(definition.default)
          end
        end

        def default_precedence?
          precedence_set == Precedence::DEFAULT
        end

        def settings?
          @definition.is_settings
        end

        def values_per_precedence
          values = {} #: Hash[Precedence::Value, option_value]
          each_value_by_precedence { |precedence, value, _config_id| values[precedence] = value }
          values
        end

        # @api private
        def each_value_by_precedence
          get unless @is_set

          @value_per_precedence.dup.each do |precedence, value|
            next if value.equal?(UNSET)

            case value
            when StableConfigValue
              yield precedence, value.value, value.config_id
            else
              yield precedence, value, nil
            end
          end
          nil
        end

        private

        class StableConfigValue
          attr_reader :value, :config_id

          def initialize(value, config_id)
            @value = value
            @config_id = config_id
          end
        end
        private_constant :StableConfigValue

        def set_at_precedence(value, precedence, config_id)
          # Is there a higher precedence value set?
          if @precedence_set > precedence
            # This should be uncommon, as higher precedence values tend to
            # happen later in the application lifecycle.
            Datadog.logger.info do
              "Option '#{name_with_settings_path}' not changed to '#{value}' (precedence: #{precedence.name}) because the higher " \
                "precedence value '#{@value}' (precedence: #{@precedence_set.name}) was already set."
            end

            # But if it happens, we have to store the lower precedence value `value`
            # because it's possible to revert to it by `#unset`ting
            # the existing, higher-precedence value.
            # Effectively, we always store one value pre precedence.
            store_at_precedence(value, precedence, config_id)

            return @value
          end

          internal_set(value, precedence, config_id)
        end

        def store_at_precedence(value, precedence, config_id)
          @value_per_precedence[precedence] = config_id ? StableConfigValue.new(value, config_id) : value
        end

        def coerce_env_variable(value)
          env_parser = @definition.env_parser
          return context_exec(value, &env_parser) if env_parser

          case @definition.type
          when :hash
            values = value.split(",") # By default we only want to support comma separated strings

            values.each_with_object({}) do |v, hash| # $ Hash[String, String]
              v.gsub!(/\A[\s,]*+|[\s,]*+\Z/, "")
              next if v.empty?

              pair = v.split(":", 2)
              hash[pair[0]] = pair[1]
            end
          when :int
            Integer(value, 10)
          when :float
            Float(value)
          when :array
            values = value.split(",")

            values.each_with_object([]) do |v, arr| # $ Array[String]
              v.gsub!(/\A[\s,]*+|[\s,]*+\Z/, "")
              next if v.empty?

              arr << v
            end
          when :bool
            string_value = value.strip
            string_value = string_value.downcase
            string_value == "true" || string_value == "1"
          when :string, NilClass
            value
          else
            raise InvalidDefinitionError,
              "The option #{name_with_settings_path} is using an unsupported type option for env coercion `#{@definition.type}`"
          end
        end

        # For errors caused by illegal option declarations
        class InvalidDefinitionError < StandardError
        end

        def validate_type(value)
          raise_error = false

          valid_type = validate(@definition.type, value)

          unless valid_type
            raise_error = if @definition.type_options[:nilable]
              !value.is_a?(NilClass)
            else
              true
            end
          end

          if raise_error
            error_msg = if @definition.type_options[:nilable]
              "The setting `#{name_with_settings_path}` inside your app's `Datadog.configure` block expects a " \
              "#{@definition.type} or `nil`, but a `#{value.class}` was provided (#{value.inspect})." \
            else
              "The setting `#{name_with_settings_path}` inside your app's `Datadog.configure` block expects a " \
              "#{@definition.type}, but a `#{value.class}` was provided (#{value.inspect})." \
            end

            error_msg = "#{error_msg} Please update your `configure` block. "

            raise ArgumentError, error_msg
          end

          value
        end

        def validate(type, value)
          case type
          when :string
            value.is_a?(String)
          when :int
            value.is_a?(Integer)
          when :float
            value.is_a?(Float) || value.is_a?(Integer) || value.is_a?(Rational)
          when :array
            value.is_a?(Array)
          when :hash
            value.is_a?(Hash)
          when :bool
            value.is_a?(TrueClass) || value.is_a?(FalseClass)
          when :proc
            value.is_a?(Proc)
          when :symbol
            value.is_a?(Symbol)
          when NilClass
            true # No validation is performed when option is typeless
          else
            raise InvalidDefinitionError,
              "The option #{name_with_settings_path} is using an unsupported type option `#{@definition.type}`"
          end
        end

        # Directly manipulates the current value and currently set precedence.
        def internal_set(value, precedence, config_id = nil)
          old_value = @value
          validated = validate_type(value)
          if precedence.equal?(Precedence::PROGRAMMATIC)
            case validated
            when String, TrueClass, FalseClass, Integer, Float, Array, Hash
              validated = resolve_core_programmatic_value(validated)
            end
          end
          (@value = context_exec(validated, old_value, &definition.setter)).tap do |v|
            @is_set = true
            @precedence_set = precedence
            # Store original value to ensure we can always safely call `#internal_set`
            # when restoring a value from `@value_per_precedence`, and we are only running `definition.setter`
            # on the original value, not on a value that has already been processed by `definition.setter`.
            store_at_precedence(value, precedence, config_id)
            context_exec(v, old_value, precedence, &definition.after_set) if definition.after_set
          end
        end

        def context_exec(*args, &block)
          @context.instance_exec(*args, &block)
        end

        def context_eval(&block)
          @context.instance_eval(&block)
        end

        def set_default_value
          set(default_value, precedence: Precedence::DEFAULT)
        end

        CORE_SETTING_NAMES = {"DD_ENV" => :env, "DD_SERVICE" => :service, "DD_VERSION" => :version}.freeze
        private_constant :CORE_SETTING_NAMES

        def core_environment_name
          return unless defined?(CoreConfigResolver)

          env = definition.env
          return unless env

          type = definition.type
          parser = definition.env_parser
          if parser && type != :float
            return unless env == "DD_TAGS" && defined?(TAGS_ENVIRONMENT_PARSER) && parser.equal?(TAGS_ENVIRONMENT_PARSER)
          end

          case type
          when :string
            env if CORE_SETTING_NAMES.key?(env) && definition.setter.equal?(OptionDefinition::IDENTITY)
          when :bool
            env if STARTUP_BOOLEAN_OPTIONS.key?(env)
          when :int
            env if STARTUP_INTEGER_OPTIONS.key?(env)
          when :float
            env if STARTUP_FLOAT_OPTIONS.key?(env)
          when :array
            env if STARTUP_ARRAY_OPTIONS.key?(env)
          when :hash
            env if STARTUP_MAP_OPTIONS.key?(env)
          end
        end

        def set_environment_values
          env = core_environment_name
          unless env && definition.type == :string
            each_environment_value(resolve_core: !env.nil?) do |precedence, value, config_id|
              set_at_precedence(value, precedence, config_id)
            end
            return
          end

          values = {} #: Hash[Precedence::Value, startup_string_source]
          each_environment_value do |precedence, value, config_id|
            input = value #: String
            values[precedence] = [input, config_id]
            if definition.after_set
              apply_core_environment_values(env, values)
              values.clear
            end
          end
          apply_core_environment_values(env, values)
        end

        def apply_core_environment_values(env, values)
          return if values.empty?

          if values.all? { |_precedence, (value, _config_id)| wire_compatible_string?(value) }
            layers = values.map do |precedence, (value, config_id)|
              core_layer(precedence.origin, env, value, config_id: config_id)
            end
            sources = resolve_core_values(env, layers)
          end

          values.each_pair do |precedence, (value, config_id)|
            if (source = sources&.[](precedence.origin))
              resolved, resolved_id = source
              set_at_precedence((resolved == value) ? value : resolved, precedence, resolved_id)
            else
              set_at_precedence(value, precedence, config_id)
            end
          end
        end

        def resolve_core_programmatic_value(value)
          env = core_environment_name
          return value unless env

          comparable = value
          case value
          when String
            return value unless CORE_SETTING_NAMES[env] == definition.name

            string = core_programmatic_string(value)
            return value unless string

            comparable = string
            name = definition.name.to_s
            encoded = {kind: "string", value: string} #: StartupConfig::wire_value
          when Integer
            name = STARTUP_INTEGER_OPTIONS[env] || STARTUP_FLOAT_OPTIONS[env]
            return value unless name && value.bit_length <= 63

            encoded = {kind: "number", value: value} #: StartupConfig::wire_value
          when Float
            name = STARTUP_FLOAT_OPTIONS[env]
            return value unless name && (encoded = encode_core_float(value))
          when Array
            name = STARTUP_ARRAY_OPTIONS[env]
            return value unless name && value.instance_of?(Array)

            items = Array.new(value).map do |item|
              string = core_programmatic_string(item)
              return value unless string

              string
            end
            comparable = items
            strings = items.map { |item| {kind: "string", value: item} } #: Array[StartupConfig::wire_string]
            encoded = {kind: "array", value: strings} #: StartupConfig::wire_value
          when Hash
            name = STARTUP_MAP_OPTIONS[env]
            return value unless name && value.instance_of?(Hash)

            values = {}.replace(value)
            return value if values.compare_by_identity?

            map = values.each_with_object({}) do |(key, item), copy| # $ Hash[String, String]
              name_string = core_programmatic_string(key)
              value_string = core_programmatic_string(item)
              return value unless name_string && value_string

              copy[name_string] = value_string
            end

            comparable = map
            encoded = {kind: "map", value: map} #: StartupConfig::wire_value
          else
            name = STARTUP_BOOLEAN_OPTIONS[env]
            return value unless name

            encoded = {kind: "boolean", value: value} #: StartupConfig::wire_value
          end
          resolved = resolve_core_source(name, encoded, Precedence::PROGRAMMATIC.origin)&.first
          (resolved.nil? || resolved == comparable) ? value : resolved
        end

        def core_layer(origin, name, value, config_id: nil)
          entry = {name: name, value: value} #: StartupConfig::entry
          entry[:config_id] = config_id if config_id
          {origin: origin, entries: [entry]}
        end

        def resolve_core_values(name, layers)
          require_relative "startup_config"

          sources = StartupConfig.resolve(layers)
          Datadog.config_init_logger.debug { "Unable to resolve #{name} with libdatadog startup config" } unless sources
          sources
        end

        def resolve_core_source(name, value, origin, config_id: nil)
          layer = core_layer(origin, name, value, config_id: config_id)
          resolve_core_values(name, [layer])&.[](origin)
        end

        def encode_core_float(value)
          return if value.nan?

          # @type var number: Float | "Infinity" | "-Infinity"
          number = case value.infinite?
          when 1 then "Infinity"
          when -1 then "-Infinity"
          else value
          end
          {kind: "number", value: number} #: StartupConfig::wire_number
        end

        def core_programmatic_string(value)
          return unless value.is_a?(String)

          string = String.new(value)
          string if wire_compatible_string?(string)
        end

        def wire_compatible_string?(value)
          value.ascii_only? || (value.encoding == ::Encoding::UTF_8 && value.valid_encoding?)
        end

        def each_environment_value(resolve_core: false)
          local = StableConfig.configuration[:local]
          if local && (local_config = local[:config])
            precedence = Precedence::LOCAL_STABLE
            source = get_value_from(local_config, "local", core_origin: resolve_core ? precedence.origin : nil, config_id: local[:id])
            yield precedence, source[0], source[1] if source
          end

          precedence = Precedence::ENVIRONMENT
          source = get_value_from_env(core_origin: resolve_core ? precedence.origin : nil)
          yield precedence, source[0], source[1] if source

          fleet = StableConfig.configuration[:fleet]
          return unless fleet && (fleet_config = fleet[:config])

          precedence = Precedence::FLEET_STABLE
          source = get_value_from(fleet_config, "fleet", core_origin: resolve_core ? precedence.origin : nil, config_id: fleet[:id])
          yield precedence, source[0], source[1] if source
        end

        def coerce_source_value(value, env, core_origin:, config_id: nil)
          type = definition.type
          if core_origin && type == :float
            parsed = coerce_env_variable(value)
            return if parsed.nil?
            return [parsed, config_id] unless parsed.is_a?(Float) && (input = encode_core_float(parsed))

            return resolve_core_source(env, input, core_origin, config_id: config_id) || [parsed, config_id]
          end

          collection = type == :array || type == :hash
          if core_origin && (!collection || value.encoding == ::Encoding::UTF_8) && wire_compatible_string?(value)
            resolved = resolve_core_source(env, value, core_origin, config_id: config_id)
            return resolved if resolved
          end

          parsed = coerce_env_variable(value)
          [parsed, config_id] unless parsed.nil?
        end

        def get_value_from_env(core_origin: nil)
          env = definition.env
          return unless env

          value = DATADOG_ENV[env]
          coerce_source_value(value, env, core_origin: core_origin) unless value.nil?
        rescue ArgumentError
          # This will be raised when the type is set to :int or :float but an invalid env var value is provided.
          raise ArgumentError,
            # ArgumentError will be thrown from coerce_env_variable, so we've already checked that env is not nil.
            # @type var env: String
            "Expected environment variable #{DATADOG_ENV.resolve_env(env)} " \
            "to be a #{definition.type}, but '#{value}' was provided."
        end

        def get_value_from(source_env, source_name, core_origin: nil, config_id: nil)
          env = definition.env
          return unless env

          # An instance of ConfigHelper could be used with any Hash but this is the only place where
          # it's used with something else than ENV, let's keep it simple for now by overriding the source_env parameter.
          value = DATADOG_ENV.get_environment_variable(env, source_env: source_env)
          coerce_source_value(value, env, core_origin: core_origin, config_id: config_id) unless value.nil?
        rescue ArgumentError
          # This will be raised when the type is set to :int or :float but an invalid env var value is provided.
          raise ArgumentError,
            # ArgumentError will be thrown from coerce_env_variable, so we've already checked that env is not nil.
            # @type var env: String
            "Expected #{source_name} configuration file variable #{DATADOG_ENV.resolve_env(env, source_env: source_env)} " \
            "to be a #{definition.type}, but '#{value}' was provided."
        end

        # Anchor object that represents a value that is not set.
        # This is necessary because `nil` is a valid value to be set.
        UNSET = Object.new
        private_constant :UNSET
      end
    end
  end
end
