require_relative "lockfile_edit"

namespace :dependency do
  desc "Edit one gem's lockfile versions and checksums without resolving: dependency:edit[GEM,VERSION,REQUIREMENT]"
  task :edit, [:gem, :version, :requirement] do |_t, args|
    abort "Usage: dependency:edit[GEM,VERSION,REQUIREMENT]" unless args[:gem] && args[:version]

    requirement = [args[:requirement], *args.extras].join(", ") if args[:requirement]
    LockfileEdit.new(args[:gem], args[:version], requirement: requirement).call
  end
end
