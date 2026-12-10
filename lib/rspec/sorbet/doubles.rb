# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module RSpec
  module Sorbet
    module Doubles
      extend T::Sig
      extend T::Helpers

      requires_ancestor { Kernel }

      sig { void }
      def allow_doubles!
        reset! if configured

        self.existing_inline_type_error_handler = T::Configuration.instance_variable_get(
          :@inline_type_error_handler,
        )
        T::Configuration.inline_type_error_handler = proc do |error, opts|
          inline_type_error_handler(error, opts)
        end

        self.existing_call_validation_error_handler = T::Configuration.instance_variable_get(
          :@call_validation_error_handler,
        )
        T::Configuration.call_validation_error_handler = proc do |signature, opts|
          call_validation_error_handler(signature, opts)
        end

        self.configured = true
      end

      sig { params(clear_existing: T::Boolean).void }
      def reset!(clear_existing: false)
        if clear_existing
          self.existing_inline_type_error_handler = nil
          self.existing_call_validation_error_handler = nil
        end

        T::Configuration.instance_variable_set(
          :@inline_type_error_handler,
          existing_inline_type_error_handler,
        )
        T::Configuration.instance_variable_set(
          :@call_validation_error_handler,
          existing_call_validation_error_handler,
        )

        self.configured = false
      end

      alias_method :allow_instance_doubles!, :allow_doubles!

      private

      sig { returns(T.nilable(Proc)) }
      attr_accessor :existing_inline_type_error_handler

      sig { returns(T.nilable(T.proc.params(signature: T.untyped, opts: T::Hash[T.untyped, T.untyped]).void)) }
      attr_accessor :existing_call_validation_error_handler

      sig { returns(T.nilable(T::Boolean)) }
      attr_accessor :configured

      # rubocop:disable Layout/LineLength
      INLINE_DOUBLE_REGEX =
        T.let(/T.(?:let|cast): Expected type (?:T.(?<t_method>any|nilable|class_of)\()*(?<expected_types>[a-zA-Z0-9:: ,]*)(\))*, got (?:type .* with value )?#<(?<double_type>Instance|Class|Object)?Double([\(]|[ ])(?<doubled_type>[a-zA-Z0-9:: ,]*)(\))?/.freeze, Regexp)
      # rubocop:enable Layout/LineLength

      sig { params(signature: T.untyped, opts: T.untyped).void }
      def handle_call_validation_error(signature, opts)
        raise TypeError, opts[:pretty_message] unless @existing_call_validation_error_handler

        @existing_call_validation_error_handler.call(signature, opts)
      end

      sig { params(error: Exception, opts: T::Hash[T.untyped, T.untyped]).void }
      def inline_type_error_handler(error, opts)
        case error
        when TypeError
          raise error if fails_with_doubles_allowed?(opts)

          message = error.message
          return if unable_to_check_type_for_message?(message)

          raise error unless (match = message.match(INLINE_DOUBLE_REGEX))

          t_method = match[:t_method]
          expected_types = T.must(match[:expected_types]).split(",").map do |expected_type|
            Object.const_get(expected_type.strip)
          end
          double_type = match[:double_type]
          return if double_type.nil?

          doubled_type = Object.const_get(T.must(match[:doubled_type]))

          if double_type == "Class"
            raise error if t_method != "class_of"

            valid = expected_types.any? do |expected_type|
              doubled_type <= expected_type
            end
            raise error unless valid
          end

          valid = expected_types.any? do |expected_type|
            doubled_type.ancestors.include?(expected_type)
          end
          raise error unless valid
        else
          raise error
        end

        handler = existing_inline_type_error_handler
        return unless handler

        # Like `T::Configuration`, only pass `opts` to handlers that take them.
        handler.arity == 1 ? handler.call(error) : handler.call(error, opts)
      end

      sig { params(message: String).returns(T::Boolean) }
      def unable_to_check_type_for_message?(message)
        double_message_with_ellipsis?(message) ||
          typed_array_message?(message)
      end

      VERIFYING_DOUBLE_OR_DOUBLE =
        T.let(/(RSpec::Mocks::(Instance|Class|Object)VerifyingDouble|(Instance|Class|Object)?Double)/.freeze, Regexp)

      sig { params(message: String).returns(T::Boolean) }
      def double_message_with_ellipsis?(message)
        message.include?("...") && message.match?(VERIFYING_DOUBLE_OR_DOUBLE)
      end

      TYPED_ARRAY_MESSAGE = T.let(/got T::Array/.freeze, Regexp)

      sig { params(message: String).returns(T::Boolean) }
      def typed_array_message?(message)
        message.match?(TYPED_ARRAY_MESSAGE)
      end

      # Matches every test double with `===`, as specs can stub a double's `is_a?`.
      # Its sigs are static-only, as older sorbet-runtime versions lack `T.anything` and some of these methods.
      class DoubleType < T::Types::Base
        T::Sig::WithoutRuntime.sig { override.returns(String) }
        def name
          "RSpec::Mocks::TestDouble"
        end

        T::Sig::WithoutRuntime.sig { override.params(obj: T.anything).returns(T::Boolean) }
        def valid?(obj)
          # There are no doubles before `rspec-mocks` loads, so don't make RSpec autoload it here.
          return false unless defined?(RSpec::Mocks::TestDouble)

          RSpec::Mocks::TestDouble === obj
        end

        T::Sig::WithoutRuntime.sig { override.void }
        def build_type; end

        T::Sig::WithoutRuntime.sig { override.void }
        def build_lazy_fields; end
      end

      DOUBLE_TYPE = T.let(DoubleType.new, DoubleType)

      sig { params(opts: T::Hash[T.untyped, T.untyped]).returns(T::Boolean) }
      def fails_with_doubles_allowed?(opts)
        type = opts[:type]
        return false if type.nil?

        value = opts[:value]
        allowed = allowing_doubles(T::Utils.coerce(type))
        # Sorbet only checks `T::Utils.check_type_recursive!` recursively.
        opts[:kind] == "T.check_type_recursive!" ? !allowed.recursively_valid?(value) : !allowed.valid?(value)
      end

      sig { params(type: T::Types::Base).returns(T::Types::Base) }
      def allowing_doubles(type)
        allowed = case type
        when T::Types::Union
          T::Types::Union.new(type.types.map { |member| allowing_doubles(member) })
        when T::Types::FixedArray
          T::Types::FixedArray.new(type.types.map { |member| allowing_doubles(member) })
        when T::Types::FixedHash
          T::Types::FixedHash.new(type.types.transform_values { |member| allowing_doubles(member) })
        when T::Types::TypedHash
          T::Types::TypedHash.new(keys: allowing_doubles(type.keys), values: allowing_doubles(type.values))
        when T::Types::TypedEnumerable
          T::Types::Intersection.new([type.underlying_class, T::Types::TypedEnumerable.new(allowing_doubles(type.type))])
        else
          type
        end
        T::Types::Union.new([DOUBLE_TYPE, allowed])
      end

      sig { params(signature: T.untyped, opts: T::Hash[T.untyped, T.untyped]).void }
      def call_validation_error_handler(signature, opts)
        should_raise = true

        message = opts.fetch(:pretty_message, opts.fetch(:message, ""))
        if message.match?(VERIFYING_DOUBLE_OR_DOUBLE) && !fails_with_doubles_allowed?(opts)
          typing = opts[:type]
          value = opts[:value].is_a?(Array) ? opts[:value].first : opts[:value]
          target = value.instance_variable_get(:@doubled_module)&.target

          return if target.nil?

          case typing
          when T::Types::TypedArray, T::Types::TypedEnumerable
            typing = typing.type
          end

          case typing
          when T::Types::ClassOf
            should_raise = !(target <= typing.type)
          when T::Types::Simple
            should_raise = !target.ancestors.include?(typing.raw_type)
          when T::Types::Union
            valid = typing.types.any? do |type|
              next false unless type.respond_to?(:raw_type)

              target.ancestors.include?(type.raw_type)
            end
            should_raise = !valid
          else
            should_raise = !target.ancestors.include?(typing)
          end
        end

        handle_call_validation_error(signature, opts) if should_raise
      end
    end
  end
end
