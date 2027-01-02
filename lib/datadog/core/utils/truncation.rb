# frozen_string_literal: true

module Datadog
  module Core
    module Utils
      # Helper methods for truncating data
      module Truncation
        # Number of leading characters, and of trailing characters, that an
        # error message keeps of a value whose size is unbounded.
        ERROR_VALUE_KEPT_LENGTH = 1000

        def self.truncate_in_middle(string, max_prefix_length, max_suffix_length)
          max_length = max_prefix_length + 3 + max_suffix_length
          if string.length > max_length
            "#{string[0...max_prefix_length]}...#{string[-max_suffix_length..-1]}"
          else
            string
          end
        end

        # Truncates +string+, a value of unbounded size that an error message
        # includes, to its first and last {ERROR_VALUE_KEPT_LENGTH} characters.
        #
        # @param string [String] the value to truncate
        # @return [String] the truncated value
        def self.truncate_error_value(string)
          truncate_in_middle(string, ERROR_VALUE_KEPT_LENGTH, ERROR_VALUE_KEPT_LENGTH)
        end

        # Describes +exception+ by its class and its message, with the message
        # truncated by {.truncate_error_value}.
        #
        # @param exception [Exception] the exception to describe
        # @return [String] the description
        def self.describe_exception(exception)
          "#{exception.class}: #{truncate_error_value(exception.message)}"
        end

        # Describes +exception+ as {.describe_exception} does, followed by its
        # backtrace truncated by {.truncate_error_value}.
        #
        # @param exception [Exception] the exception to describe
        # @return [String] the description
        def self.describe_exception_with_backtrace(exception)
          "#{describe_exception(exception)}: #{truncate_error_value(Array(exception.backtrace).join("\n"))}"
        end
      end
    end
  end
end
