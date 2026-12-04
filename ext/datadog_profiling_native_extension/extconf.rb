# rubocop:disable Style/StderrPuts
# rubocop:disable Style/GlobalVars

require_relative "native_extension_helpers"
require_relative "../libdatadog_extconf_helpers"

SKIPPED_REASON_FILE = "#{__dir__}/skipped_reason.txt".freeze
# Not a problem if the file doesn't exist or we can't delete it
begin
  File.delete(SKIPPED_REASON_FILE)
rescue
  nil
end

def skip_building_extension!(reason)
  fail_install_if_missing_extension =
    Datadog::Profiling::NativeExtensionHelpers.fail_install_if_missing_extension?

  $stderr.puts(
    Datadog::Profiling::NativeExtensionHelpers::Supported.failure_banner_for(
      **reason,
      fail_install: fail_install_if_missing_extension,
    ),
  )

  File.write(
    SKIPPED_REASON_FILE,
    Datadog::Profiling::NativeExtensionHelpers::Supported.render_skipped_reason_file(**reason),
  )

  if fail_install_if_missing_extension
    require "mkmf"
    Logging.message(
      "[datadog] Failure cause: " \
      "#{Datadog::Profiling::NativeExtensionHelpers::Supported.render_skipped_reason_file(**reason)}\n",
    )
  else
    File.write("Makefile", "all install clean: # dummy makefile that does nothing")
  end

  exit
end

unless Datadog::Profiling::NativeExtensionHelpers::Supported.supported?
  skip_building_extension!(Datadog::Profiling::NativeExtensionHelpers::Supported.unsupported_reason)
end

$stderr.puts(
  %(
+------------------------------------------------------------------------------+
| ** Preparing to build the datadog profiling native extension... **           |
|                                                                              |
| If you run into any failures during this step, you can set the               |
| `DD_PROFILING_NO_EXTENSION` environment variable to `true` e.g.              |
| `$ DD_PROFILING_NO_EXTENSION=true bundle install` to skip this step.         |
|                                                                              |
| If you disable this extension, the Datadog Continuous Profiler will          |
| not be available, but all other datadog features will work fine!             |
|                                                                              |
| If you needed to use this, please tell us why on                             |
| <https://github.com/DataDog/dd-trace-rb/issues/new> so we can fix it :\)      |
|                                                                              |
| Thanks for using datadog! You rock!                                          |
+------------------------------------------------------------------------------+

),
)

# NOTE: we MUST NOT require 'mkmf' before we check the #skip_building_extension? because the require triggers checks
# that may fail on an environment not properly setup for building Ruby extensions.
require "mkmf"
Datadog::LibdatadogExtconfHelpers.dump_mkmf_log_on_failure!

Logging.message("[datadog] Using compiler:\n")
xsystem("#{CONFIG["CC"]} -v")
Logging.message("[datadog] End of compiler information\n")

CLANG = have_macro("__clang__")

# Clang's -Weverything enables every warning on the face of the earth. It's great for uncovering issues in the
# profiler, but it also produces a lot of noise from Ruby and other dependency headers. We use -isystem to mark
# their include directories as system directories so Clang suppresses most warnings from those headers.
# Also, legacy Rubies trigger even more warnings so this is scoped to Ruby 3.x to avoid dealing with that.
#
# @ivoanjo: All this patching of headers and build paths for clang makes me slightly nervous hence I didn't do this
# "by default" for all clang setups and only enabled it in CI.
CLANG_WEVERYTHING = ENV["DATADOG_GEM_CI"] == "true" && CLANG && RUBY_VERSION >= "3"

if CLANG_WEVERYTHING
  $INCFLAGS.gsub!(/-I(?=\$\((?:arch_hdrdir|hdrdir)\))/, "-isystem ")
end

# We must *never* `append_cflags "-Wall"` or `append_cflags "-Wextra"`, because those add the flag at the end,
# which then overrides earlier -Wno-* flags from RbConfig::CONFIG["warnflags"], and causes errors if -Werror is added.
# There is no need to add them anyway, Ruby since 1.9 has RbConfig::CONFIG["warnflags"] starting with "-Wall -Wextra ".

# Because we can't control what compiler versions our customers use, shipping with -Werror by default is a no-go.
# But we can enable it in CI, so that we quickly spot any new warnings that just got introduced.
append_cflags "-Werror" if ENV["DATADOG_GEM_CI"] == "true"

# TEMPORARY STOPGAP: libdatadog v36's vendored `common.h` ships duplicate typedefs
# (a header-dedup regression), which `-Werror` turns into fatal
# `-Wtypedef-redefinition` errors under C11/gnu11. Keep it a warning until a fixed
# header lands upstream in libdatadog/libdatadog-rb. Remove this once that ships.
append_cflags "-Wno-error=typedef-redefinition" if ENV["DATADOG_GEM_CI"] == "true"

unless try_cflags("-std=gnu11") && have_type("atomic_int", ["stdatomic.h"])
  skip_building_extension!(Datadog::Profiling::NativeExtensionHelpers::Supported::COMPILER_C11_MISSING)
end
$CFLAGS += " -std=gnu11"

# Surprisingly not included in -Wall -Wextra
append_cflags "-Wshadow"

# Allow defining variables at any point in a function
append_cflags "-Wno-declaration-after-statement"

# GCC silently accepts unknown -Wno-* flags when append_cflags compiles its test program.
# It only reports them when something else triggers a diagnostic, so keep these Clang flags out of GCC builds.
if CLANG
  # Ruby defines RUBY_Qnil as a cast of the enum constant with the same name, so Clang warns every time we use Qnil.
  append_cflags "-Wno-disabled-macro-expansion"

  # With older Ruby headers or older Clang, Ruby method registration can trigger warnings.
  append_cflags "-Wno-used-but-marked-unused" if RUBY_VERSION < "3" || try_constant("__clang_major__") < 17

  # We require C11 above, so using _Atomic and _Static_assert is fine.
  append_cflags "-Wno-pre-c11-compat"

  # Clang before 17 checks our uses of C11 _Alignof against C++98, even though we compile the profiler as C.
  append_cflags "-Wno-c++98-compat"

  # Clang warns whenever it adds padding to align struct fields, even when the struct is already as small as it can be.
  # We leave this warning off in normal builds and use it when tuning a specific struct's size.
  append_cflags "-Wno-padded"

  # We use _native_* for C callbacks so they're easy to match to their Ruby methods.
  append_cflags "-Wno-reserved-identifier"

  # This is a C++ compatibility warning. C lets us convert void * to a typed pointer implicitly, but C++ requires a cast.
  append_cflags "-Wno-implicit-void-ptr-cast"

  # The serializer uses variable-length arrays so shallow samples use less stack.
  # The sampling frame limit bounds their size even for the deepest samples.
  append_cflags "-Wno-vla"

  # We use PRIsVALUE to print Ruby objects. Clang reads it as a signed integer format
  # and warns whenever we pass the unsigned VALUE that Ruby expects.
  append_cflags "-Wno-format-signedness"

  # Clang warns about ordinary C array indexing, even in loops bounded by the array length.
  # We fixed the cases where the warning helped simplify the code. For many of the remaining
  # cases, wrapping a simple array access would make the bounds harder to see.
  append_cflags "-Wno-unsafe-buffer-usage"
end

# If we forget to include a Ruby header, the function call may still appear to work, but then
# cause a segfault later. Let's ensure that never happens.
append_cflags "-Werror-implicit-function-declaration"

# The native extension is not intended to expose any symbols/functions for other native libraries to use;
# the sole exception being `Init_datadog_profiling_native_extension` which needs to be visible for Ruby to call it when
# it `dlopen`s the library.
#
# By setting this compiler flag, we tell it to assume that everything is private unless explicitly stated.
# For more details see https://gcc.gnu.org/wiki/Visibility
append_cflags "-fvisibility=hidden"

# Let the linker discard unused native code and data, including bundled zstd APIs.
if RUBY_PLATFORM.include?("linux")
  append_cflags ["-ffunction-sections", "-fdata-sections"]
  append_ldflags "-Wl,--gc-sections"
elsif RUBY_PLATFORM.include?("darwin")
  append_ldflags "-Wl,-dead_strip"
end

# Avoid legacy C definitions
append_cflags "-Wold-style-definition"

if ENV["DDTRACE_DEBUG"] == "true"
  $defs << "-DDD_DEBUG"
  CONFIG["optflags"] = "-O0"
  CONFIG["debugflags"] = "-ggdb3"
end

if RUBY_PLATFORM.include?("linux")
  # Supposedly, the correct way to do this is
  # ```
  # have_library 'pthread'
  # have_func 'pthread_getcpuclockid'
  # ```
  # but it's slower to build
  # so instead we just assume that we have the function we need on Linux, and nowhere else
  $defs << "-DHAVE_PTHREAD_GETCPUCLOCKID"
elsif RUBY_PLATFORM.include?("darwin")
  # On macOS, we use Mach thread APIs to get per-thread CPU time
  $defs << "-DHAVE_MACH_THREAD_INFO"
end

have_func "malloc_stats"

$defs << "-DHAVE_ZJIT_FRAME" if RUBY_VERSION >= "4.1"

# On older Rubies, there was no primitive mutex and condition variable implemented in `thread_sync.rb` (internal)
$defs << "-DNO_PRIMITIVE_MUTEX_AND_CONDITION_VARIABLE" if RUBY_VERSION < "4"

# This symbol is exclusively visible on certain Ruby versions: 2.6 to 3.2, as well as 3.4 (but not 4.0+)
# It's only used to get extra information about an object when a failure happens, so it's a "very nice to have" but not
# actually required for correct behavior of the profiler.
$defs << "-DNO_RB_OBJ_INFO" if RUBY_VERSION.start_with?("2.5", "3.3", "4.")

# On older Rubies, rb_postponed_job_preregister/rb_postponed_job_trigger did not exist
$defs << "-DNO_POSTPONED_TRIGGER" if RUBY_VERSION < "3.3"

# On older Rubies, M:N threads were not available
$defs << "-DNO_MN_THREADS_AVAILABLE" if RUBY_VERSION < "3.3"

# On Rubies before 3.0, there were no Ractors, so there's no need to include the ractor header at all
$defs << "-DNO_RACTOR_HEADER_INCLUDE" if RUBY_VERSION < "3"

# On older Rubies, some of the Ractor internal APIs were directly accessible
$defs << "-DUSE_RACTOR_INTERNAL_APIS_DIRECTLY" if RUBY_VERSION < "3.3"

# On older Rubies, there was no GVL instrumentation API and APIs created to support it
$defs << "-DNO_GVL_INSTRUMENTATION" if RUBY_VERSION < "3.2"

# On older Rubies, rb_class_attached_object is not available
$defs << "-DNO_CLASS_ATTACHED_OBJECT" if RUBY_VERSION < "3.2"

# On older Rubies, rb_mod_name allocates (rb_str_dup); use rb_attr_get(__classpath__) instead
$defs << "-DNO_ALLOC_FREE_MOD_NAME" if RUBY_VERSION < "2.7"

# rb_internal_thread_specific_*()
$defs << "-DHAVE_RUBY_THREAD_STORAGE_API" if RUBY_VERSION >= "3.3"

# RCLASS_EXT(mod)->permanent_classpath
$defs << "-DHAVE_PERMANENT_CLASSPATH" if RUBY_VERSION >= "3.3"

# On older Rubies, there was no struct rb_native_thread. See private_vm_api_acccess.c for details.
$defs << "-DNO_RB_NATIVE_THREAD" if RUBY_VERSION < "3.2"

# On older Rubies, there was no struct rb_thread_sched (it was struct rb_global_vm_lock_struct)
$defs << "-DNO_RB_THREAD_SCHED" if RUBY_VERSION < "3.2"

# On older Rubies, the first_lineno inside a location was a VALUE and not a int (https://github.com/ruby/ruby/pull/6430)
$defs << "-DNO_INT_FIRST_LINENO" if RUBY_VERSION < "3.2"

# On older Rubies, "pop" was not a primitive operation
$defs << "-DNO_PRIMITIVE_POP" if RUBY_VERSION < "3.2"

# We could support this for older Rubies, but since this only gets used by the OTEL context extraction, and that
# use-case is only for 3.1+, we didn't bother supporting it farther back yet.
$defs << "-DNO_CURRENT_FIBER_FOR" if RUBY_VERSION < "3.1"

# On older Rubies, there was no tid member in the internal thread structure
$defs << "-DNO_THREAD_TID" if RUBY_VERSION < "3.1"

# On older Rubies, there was no jit_return member on the rb_control_frame_t struct
$defs << "-DNO_JIT_RETURN" if RUBY_VERSION < "3.1"

# internal/class.h is available since 3.0
$defs << "-DNO_INTERNAL_CLASS_HEADER_INCLUDE" if RUBY_VERSION < "3"

# On older Rubies, there are no Ractors
$defs << "-DNO_RACTORS" if RUBY_VERSION < "3"

# On older Rubies, rb_imemo_name did not exist
$defs << "-DNO_IMEMO_NAME" if RUBY_VERSION < "3"

# On older Rubies, objects would not move
$defs << "-DNO_T_MOVED" if RUBY_VERSION < "2.7"

# Ruby 2.7 made rb_hash_bulk_insert public. Earlier versions use the fallback in ruby_helpers.h.
$defs << "-DNO_RB_HASH_BULK_INSERT" if RUBY_VERSION < "2.7"

# On older Rubies, rb_global_vm_lock_struct did not include the owner field
$defs << "-DNO_GVL_OWNER" if RUBY_VERSION < "2.6"

# On older Rubies, there was no thread->invoke_arg
$defs << "-DNO_THREAD_INVOKE_ARG" if RUBY_VERSION < "2.6"

# On older Rubies, there was no ISEQ_TYPE_PLAIN iseq type
$defs << "-DNO_ISEQ_TYPE_PLAIN" if RUBY_VERSION < "2.6"

# If we got here, libdatadog is available and loaded
$stderr.puts("Using libdatadog #{Libdatadog::VERSION} from #{Libdatadog.pkgconfig_folder}")

unless Datadog::LibdatadogExtconfHelpers.configure_libdatadog(extconf_folder: __dir__, system_headers: CLANG_WEVERYTHING)
  skip_building_extension!(Datadog::Profiling::NativeExtensionHelpers::Supported::FAILED_TO_CONFIGURE_LIBDATADOG)
end

Datadog::LibdatadogExtconfHelpers.add_libdatadog_version_define

# Tag the native extension library with the Ruby version and Ruby platform.
# This makes it easier for development (avoids "oops I forgot to rebuild when I switched my Ruby") and ensures that
# the wrong library is never loaded.
# When requiring, we need to use the exact same string, including the version and the platform.
EXTENSION_NAME = "datadog_profiling_native_extension.#{RUBY_VERSION}_#{RUBY_PLATFORM}".freeze

$headers.concat(Dir["#{$srcdir}/miteruby/*.h", "#{$srcdir}/miteruby/hashtable/*.h"])
create_header

# We rely on the datadog-ruby_core_source gem to get access to private VM headers.
# This gem ships source code copies of these VM headers for the different Ruby VM versions;
# see https://github.com/DataDog/datadog-ruby_core_source for details

require "datadog/ruby_core_source"
ruby_include, = dir_config("ruby") # allow user to pass in non-standard core include directory
if CLANG_WEVERYTHING && ruby_include
  ruby_include.split(File::PATH_SEPARATOR).each do |directory|
    include_flag = ["-I#{directory}"].quote.first
    $CPPFLAGS.sub!(/(?<!\S)#{Regexp.escape(include_flag)}(?!\S)/) { "-isystem #{Shellwords.escape(directory)}" }
  end
end

# This is a workaround for a weird issue...
#
# The mkmf tool defines a `with_cppflags` helper that datadog-ruby_core_source uses. This helper temporarily
# replaces `$CPPFLAGS` (aka the C pre-processor [not c++!] flags) with a different set when doing something.
#
# The datadog-ruby_core_source gem uses `with_cppflags` during makefile generation to inject extra headers into the
# path. But because `with_cppflags` replaces `$CPPFLAGS`, well, the default `$CPPFLAGS` are not included in the
# makefile.
#
# This is a problem because the default `$CPPFLAGS` carries configuration that was set when Ruby was being built.
# Thus, if we ignore it, we don't compile the profiler with the exact same configuration as Ruby.
# In practice, this can generate crashes and weird bugs if the Ruby configuration is tweaked in a manner that
# changes some of the internal structures that the profiler relies on. Concretely, setting for instance
# `VM_CHECK_MODE=1` when building Ruby will trigger this issue (because somethings in structures the profiler reads
# are ifdef'd out using this setting).
#
# To workaround this issue, we override `with_cppflags` for datadog-ruby_core_source to still include `$CPPFLAGS`.
Datadog::RubyCoreSource.define_singleton_method(:with_cppflags) do |newflags, &block|
  # Note: The `Shellwords.escape` is an additional workaround for ruby_core_source supplying
  # one unescaped -I argument containing the complete header path, not the CPPFLAGS thing above.
  core_incflag = Shellwords.escape(newflags)
  core_incflag = core_incflag.sub(/\A-I/, "-isystem ") if CLANG_WEVERYTHING
  super("#{core_incflag} #{$CPPFLAGS}", &block)
end

Datadog::RubyCoreSource
  .create_makefile_with_core(
    proc do
      headers_available =
        have_header("vm_core.h") &&
        have_header("iseq.h", "vm_core.h") &&
        # These are only used on Ruby 3+
        (RUBY_VERSION < "3" || have_header("ractor_core.h") && have_header("internal/class.h", "vm_core.h"))

      if headers_available
        # Warn on unused parameters to functions. Use `DDTRACE_UNUSED` to mark things as known-to-not-be-used.
        # This is added as late as possible because in some Rubies we support (e.g. 3.3), adding this flag before
        # checking if internal VM headers are available causes those checks to fail because of this warning (and not
        # because the headers are not available.)
        append_cflags "-Wunused-parameter"

        # Ruby's build tooling checks compiler features and headers by compiling small C programs.
        # CI treats warnings as errors, so an extra warning in one of those programs can make a
        # supported feature look unavailable. Save -Weverything for the profiler build itself.
        append_cflags "-Weverything" if CLANG_WEVERYTHING
      end

      headers_available
    end,
    EXTENSION_NAME,
  )

# rubocop:enable Style/GlobalVars
# rubocop:enable Style/StderrPuts
