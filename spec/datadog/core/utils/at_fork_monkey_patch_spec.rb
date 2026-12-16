require "datadog/core/utils/at_fork_monkey_patch"
require "timeout"

RSpec.describe Datadog::Core::Utils::AtForkMonkeyPatch do
  before { skip "Forking not supported" unless Datadog::Core::Utils::AtForkMonkeyPatch.supported? } # rubocop:disable RSpec/DescribedClass

  around(:example, :isolated_fork_registry) do |example|
    registry = Datadog::Core::Utils::AtForkMonkeyPatch
    saved = registry.snapshot_at_fork_blocks
    clear_at_fork_blocks
    example.run
  ensure
    registry.send(:replace_at_fork_blocks, saved)
  end

  def clear_at_fork_blocks
    Datadog::Core::Utils::AtForkMonkeyPatch.send(
      :replace_at_fork_blocks,
      {before: [].freeze, parent: [].freeze, child: [].freeze}.freeze,
    )
  end

  def register_hook(stage, &block)
    hooks = {before: proc {}, parent: proc {}, child: proc {}}
    hooks[stage] = block
    Datadog::Core::Utils::AtForkMonkeyPatch.at_fork_blocks(**hooks).fetch(stage)
  end

  describe "::apply!" do
    subject(:apply!) { described_class.apply! }

    context "when forking is supported" do
      before do
        if ::Process.singleton_class.ancestors.include?(Datadog::Core::Utils::AtForkMonkeyPatch::ProcessMonkeyPatch)
          skip "Monkey patch already applied (unclean state)"
        end
      end

      let(:toplevel_receiver) { TOPLEVEL_BINDING.receiver }

      context "on Ruby 3.0 or below" do
        before { skip "Test applies only to Ruby 3.0 or below" unless RubyVersion.is?("< 3.1") }

        it "applies the monkey patch" do
          expect_in_fork do
            apply!

            expect(::Process.ancestors).to include(described_class::KernelMonkeyPatch)
            expect(::Process.ancestors).to include(described_class::ProcessMonkeyPatch)
            expect(::Kernel.ancestors).to include(described_class::KernelMonkeyPatch)
            expect(toplevel_receiver.class.ancestors).to include(described_class::KernelMonkeyPatch)

            expect(::Process.method(:fork).source_location.first).to match(/.*at_fork_monkey_patch.rb/)
            expect(::Process.method(:daemon).source_location.first).to match(/.*at_fork_monkey_patch.rb/)
            expect(::Kernel.method(:fork).source_location.first).to match(/.*at_fork_monkey_patch.rb/)
            expect(toplevel_receiver.method(:fork).source_location.first).to match(/.*at_fork_monkey_patch.rb/)
          end
        end
      end

      context "on Ruby 3.1 or above" do
        before { skip "Test applies only to Ruby 3.1 or above" unless RubyVersion.is?(">= 3.1") }

        it "applies the monkey patch" do
          expect_in_fork do
            apply!

            expect(::Process.ancestors).to include(described_class::ProcessMonkeyPatch)
            expect(::Process.method(:daemon).source_location.first).to match(/.*at_fork_monkey_patch.rb/)
            expect(::Process.method(:_fork).source_location.first).to match(/.*at_fork_monkey_patch.rb/)
          end
        end

        it "does not monkey patch Kernel/Object" do
          expect_in_fork do
            apply!

            expect(::Process.ancestors).to_not include(described_class::KernelMonkeyPatch)
            expect(::Kernel.ancestors).to_not include(described_class::KernelMonkeyPatch)
            expect(toplevel_receiver.class.ancestors).to_not include(described_class::KernelMonkeyPatch)

            expect(::Process.method(:fork).source_location&.first).to_not match(/.*at_fork_monkey_patch.rb/)
            expect(::Kernel.method(:fork).source_location&.first).to_not match(/.*at_fork_monkey_patch.rb/)
            expect(toplevel_receiver.method(:fork).source_location&.first).to_not match(/.*at_fork_monkey_patch.rb/)
          end
        end
      end
    end

    context "when forking is not supported" do
      before do
        allow(described_class)
          .to receive(:supported?)
          .and_return(false)
      end

      it "skips the monkey patch" do
        is_expected.to be false
      end
    end
  end

  describe Datadog::Core::Utils::AtForkMonkeyPatch::KernelMonkeyPatch, :isolated_fork_registry do
    shared_context "fork class" do
      def new_fork_class
        Class.new.tap do |c|
          c.singleton_class.class_eval do
            prepend Datadog::Core::Utils::AtForkMonkeyPatch::KernelMonkeyPatch

            def fork(&block)
              Kernel.fork(&block)
            end
          end
        end
      end

      subject(:fork_class) { new_fork_class }

      let(:fork_result) { :fork_result }

      before do
        # Stub out actual forking, return mock result.
        # This also makes callback order deterministic.
        allow(Kernel).to receive(:fork) do |*_args, &b|
          b&.call
          fork_result
        end
      end
    end

    shared_context "at_fork callbacks" do
      let(:before_fork) { double("before") }
      let(:parent) { double("parent") }
      let(:child) { double("child") }

      before do
        Datadog::Core::Utils::AtForkMonkeyPatch.at_fork_blocks(
          before: proc { before_fork.call },
          parent: proc { parent.call },
          child: proc { child.call },
        )
      end

      after do
        clear_at_fork_blocks
      end
    end

    context "when applied to a class with forking" do
      include_context "fork class"

      it do
        is_expected.to respond_to(:fork)
      end

      describe "#fork" do
        context "when a block is not provided" do
          include_context "at_fork callbacks"

          subject(:fork) { fork_class.fork }

          context "and returns from the parent context" do
            let(:fork_result) { 1234 } # simulate parent: result is a pid

            it "runs the before and parent callbacks but not the child callbacks" do
              expect(before_fork).to receive(:call).ordered
              expect(parent).to receive(:call).ordered
              expect(child).to_not receive(:call)

              is_expected.to be fork_result
            end
          end

          context "and returns from the child context" do
            let(:fork_result) { nil } # simulate child: result is a nil

            it "runs the before and child callbacks but not the parent callbacks" do
              expect(before_fork).to receive(:call).ordered
              expect(child).to receive(:call).ordered
              expect(parent).to_not receive(:call)

              is_expected.to be nil
            end
          end
        end

        context "when a block is provided" do
          subject(:fork) { fork_class.fork(&block) }

          let(:block) { proc {} }

          context "when no callbacks are configured" do
            it "passes through to original #fork" do
              expect { |b| fork_class.fork(&b) }.to yield_control
              is_expected.to be fork_result
            end
          end

          context "when callbacks are configured" do
            include_context "at_fork callbacks"

            it "invokes all the callbacks in order" do
              # The stubbed fork invokes the wrapped block (running the child
              # callbacks) and then returns a non-nil pid (parent branch).
              expect(before_fork).to receive(:call).ordered
              expect(child).to receive(:call).ordered
              expect(parent).to receive(:call).ordered

              is_expected.to be fork_result
            end
          end
        end

        context "when a later before callback raises" do
          include_context "at_fork callbacks"

          it "runs parent cleanup and does not fork" do
            error = RuntimeError.new("before failed")
            register_hook(:before) { raise error }

            expect(before_fork).to receive(:call).ordered
            expect(parent).to receive(:call).ordered
            expect(child).to_not receive(:call)
            expect(Kernel).to_not receive(:fork)

            expect { fork_class.fork }.to raise_error(error)
          end
        end
      end
    end
  end

  describe Datadog::Core::Utils::AtForkMonkeyPatch::ProcessMonkeyPatch, :isolated_fork_registry do
    let(:_fork_result) { nil }
    let(:process_module) do
      result = _fork_result

      Module.new do
        def self.daemon(nochdir = nil, noclose = nil)
          [nochdir, noclose]
        end
        define_singleton_method(:_fork) { result }
      end
    end
    let(:before_callback) { double("before", call: true) }
    let(:parent_callback) { double("parent", call: true) }
    let(:child_callback) { double("child", call: true) }

    before do
      process_module.singleton_class.prepend(described_class)

      Datadog::Core::Utils::AtForkMonkeyPatch.at_fork_blocks(
        before: proc { before_callback.call },
        parent: proc { parent_callback.call },
        child: proc { child_callback.call },
      )
    end

    after do
      clear_at_fork_blocks
    end

    describe ".daemon" do
      it "calls the before and child at_fork callbacks around Process.daemon, but not the parent callbacks" do
        expect(process_module).to receive(:daemon).and_call_original
        expect(before_callback).to receive(:call)
        expect(child_callback).to receive(:call)
        # `daemon` kills the parent, so the parent callbacks never run.
        expect(parent_callback).to_not receive(:call)

        process_module.daemon
      end

      it "runs the before callback before the child callback" do
        calls = []
        clear_at_fork_blocks
        Datadog::Core::Utils::AtForkMonkeyPatch.at_fork_blocks(
          before: proc { calls << :before },
          parent: proc {},
          child: proc { calls << :child },
        )

        process_module.daemon

        expect(calls).to eq(%i[before child])
      end

      it "passes any arguments to Process.daemon and returns its results" do
        expect(process_module.daemon(:arg1, :arg2)).to eq([:arg1, :arg2])
      end

      it "runs parent cleanup when a later before callback raises" do
        error = RuntimeError.new("before failed")
        register_hook(:before) { raise error }

        expect(before_callback).to receive(:call).ordered
        expect(parent_callback).to receive(:call).ordered
        expect(child_callback).to_not receive(:call)

        expect { process_module.daemon }.to raise_error(error)
      end
    end

    describe "_fork" do
      context "in the child process" do
        let(:_fork_result) { 0 }

        it "triggers the before and child callbacks but not the parent callbacks" do
          expect(before_callback).to receive(:call).ordered
          expect(child_callback).to receive(:call).ordered
          expect(parent_callback).to_not receive(:call)

          expect(process_module._fork).to be 0
        end

        it "returns the result from _fork" do
          expect(process_module._fork).to be _fork_result
        end

        it "uses one callback snapshot for the complete fork lifecycle" do
          calls = []
          registered = false
          at_fork = Datadog::Core::Utils::AtForkMonkeyPatch
          register_hook(:before) do
            next if registered

            registered = true
            at_fork.at_fork_blocks(
              before: proc { calls << :late_before },
              parent: proc { calls << :late_parent },
              child: proc { calls << :late_child },
            )
          end

          process_module._fork
          expect(calls).to eq([])

          process_module._fork
          expect(calls).to eq(%i[late_before late_child])
        end
      end

      context "in the parent process" do
        let(:_fork_result) { 1234 }

        it "triggers the before and parent callbacks but not the child callbacks" do
          expect(before_callback).to receive(:call).ordered
          expect(parent_callback).to receive(:call).ordered
          expect(child_callback).to_not receive(:call)

          process_module._fork
        end

        it "returns the result from _fork" do
          expect(process_module._fork).to be _fork_result
        end
      end

      context "when the fork fails in the parent" do
        let(:process_module) do
          Module.new do
            def self.daemon(nochdir = nil, noclose = nil)
              [nochdir, noclose]
            end
            define_singleton_method(:_fork) { raise Errno::EAGAIN }
          end
        end

        it "runs the parent callbacks (not child) and re-raises" do
          expect(before_callback).to receive(:call).ordered
          expect(parent_callback).to receive(:call).ordered
          expect(child_callback).to_not receive(:call)

          expect { process_module._fork }.to raise_error(Errno::EAGAIN)
        end

        it "does not replace the fork failure when parent cleanup also fails" do
          cleanup_error = RuntimeError.new("parent cleanup failed")
          allow(parent_callback).to receive(:call).and_raise(cleanup_error)
          expect(Datadog.logger).to receive(:warn) do |&message|
            expect(message.call).to include("Parent at-fork cleanup failed", "RuntimeError: parent cleanup failed")
          end

          expect { process_module._fork }.to raise_error(Errno::EAGAIN)
        end
      end

      context "when a later before callback raises" do
        it "runs parent cleanup and does not run child callbacks" do
          error = RuntimeError.new("before failed")
          register_hook(:before) { raise error }

          expect(before_callback).to receive(:call).ordered
          expect(parent_callback).to receive(:call).ordered
          expect(child_callback).to_not receive(:call)

          expect { process_module._fork }.to raise_error(error)
        end

        it "cleans up only callback triplets whose before stage started" do
          calls = []
          error = RuntimeError.new("before failed")
          at_fork = Datadog::Core::Utils::AtForkMonkeyPatch
          at_fork.at_fork_blocks(
            before: proc do
              calls << :started_before
              raise error
            end,
            parent: proc { calls << :started_parent },
            child: proc { calls << :started_child },
          )
          at_fork.at_fork_blocks(
            before: proc { calls << :skipped_before },
            parent: proc { calls << :skipped_parent },
            child: proc { calls << :skipped_child },
          )

          expect { process_module._fork }.to raise_error(error)
          expect(calls).to eq(%i[started_before started_parent])
        end
      end
    end
  end

  shared_examples "a process-lifetime method hook registration" do |registration, stage|
    it "registers the method only for the #{stage} stage" do
      calls = []
      klass = Class.new { define_singleton_method(:hook) { calls << stage } }
      described_class.public_send(registration, klass, :hook)
      snapshot = described_class.snapshot_at_fork_blocks

      ([:before, :parent, :child] - [stage]).each { |other_stage| expect(snapshot.fetch(other_stage)).to be_empty }
      described_class.run_at_fork_blocks(stage, snapshot: snapshot)
      expect(calls).to eq([stage])
    end

    it "rejects instance receivers for process-lifetime method hooks" do
      expect { described_class.public_send(registration, Object.new, :itself) }.to raise_error(ArgumentError, /class or module/)
    end
  end

  describe "::at_fork_in_child", :isolated_fork_registry do
    it_behaves_like "a process-lifetime method hook registration", :at_fork_in_child, :child
  end

  describe "::at_fork_before_in_parent", :isolated_fork_registry do
    it_behaves_like "a process-lifetime method hook registration", :at_fork_before_in_parent, :before
  end

  describe "::run_at_fork_blocks", :isolated_fork_registry do
    after do
      clear_at_fork_blocks
    end

    %i[before parent child].each do |stage|
      it "registers and runs #{stage.inspect} blocks in registration order" do
        calls = []
        register_hook(stage) { calls << :first }
        register_hook(stage) { calls << :second }
        snapshot = described_class.snapshot_at_fork_blocks

        described_class.run_at_fork_blocks(stage, snapshot: snapshot)

        expect(calls).to eq(%i[first second])
      end
    end

    %i[parent child].each do |stage|
      it "runs every #{stage} callback before re-raising the first failure" do
        calls = []
        error = RuntimeError.new("first #{stage} failed")
        register_hook(stage) do
          calls << :first
          raise error
        end
        register_hook(stage) do
          calls << :second
          raise "second #{stage} failed"
        end
        snapshot = described_class.snapshot_at_fork_blocks

        expect { described_class.run_at_fork_blocks(stage, snapshot: snapshot) }.to raise_error(error)
        expect(calls).to eq(%i[first second])
      end
    end

    it "stops before callbacks at the first failure" do
      calls = []
      register_hook(:before) do
        calls << :first
        raise "before failed"
      end
      register_hook(:before) { calls << :second }
      snapshot = described_class.snapshot_at_fork_blocks

      expect { described_class.run_at_fork_blocks(:before, snapshot: snapshot) }.to raise_error("before failed")
      expect(calls).to eq([:first])
    end

    it "registers a callback triplet together" do
      blocks = {
        before: proc {},
        parent: proc {},
        child: proc {},
      }

      expect(described_class.at_fork_blocks(**blocks)).to eq(blocks)

      snapshot = described_class.snapshot_at_fork_blocks
      blocks.each do |stage, block|
        expect(snapshot.fetch(stage).map(&:block)).to include(block)
      end
    end

    it "publishes a new immutable registry without changing an active snapshot" do
      register_hook(:before) {}
      snapshot = described_class.snapshot_at_fork_blocks

      register_hook(:before) {}

      expect(snapshot).to be_frozen
      expect(snapshot.fetch(:before)).to be_frozen
      expect(snapshot.fetch(:before).length).to eq(1)
      expect(described_class.snapshot_at_fork_blocks.fetch(:before).length).to eq(2)
    end

    it "dispatches an empty fork lifecycle from a signal trap without locking" do
      at_fork = described_class
      clear_at_fork_blocks
      process_module = Module.new do
        define_singleton_method(:_fork) { 1234 }
      end
      process_module.singleton_class.prepend(at_fork::ProcessMonkeyPatch)
      result = nil
      error = nil
      previous_handler = Signal.trap("USR1") do
        result = process_module._fork
      rescue => e
        error = e
      end

      Process.kill("USR1", Process.pid)
      Timeout.timeout(1) { Thread.pass until result || error }

      expect(error).to be_nil
      expect(result).to eq(1234)
    ensure
      Signal.trap("USR1", previous_handler) if previous_handler
    end

    it "keeps the stages independent" do
      calls = []
      described_class.at_fork_blocks(
        before: proc { calls << :before },
        parent: proc { calls << :parent },
        child: proc { calls << :child },
      )
      snapshot = described_class.snapshot_at_fork_blocks

      described_class.run_at_fork_blocks(:before, snapshot: snapshot)
      expect(calls).to eq(%i[before])

      described_class.run_at_fork_blocks(:child, snapshot: snapshot)
      expect(calls).to eq(%i[before child])
    end

    it "runs every selected callback when one deregisters itself" do
      calls = []
      first = nil
      first = register_hook(:parent) do
        calls << :first
        described_class.remove_at_fork(:parent, first)
      end
      register_hook(:parent) { calls << :second }
      snapshot = described_class.snapshot_at_fork_blocks

      described_class.run_at_fork_blocks(:parent, snapshot: snapshot)

      expect(calls).to eq(%i[first second])
    end

    it "raises ArgumentError for an unknown stage when running" do
      snapshot = described_class.snapshot_at_fork_blocks

      expect { described_class.run_at_fork_blocks(:nonsense, snapshot: snapshot) }
        .to raise_error(ArgumentError, /Unsupported stage nonsense/)
    end
  end

  describe "::remove_at_fork", :isolated_fork_registry do
    after do
      clear_at_fork_blocks
    end

    %i[before parent child].each do |stage|
      it "stops a removed #{stage.inspect} block from running" do
        calls = []
        kept = register_hook(stage) { calls << :kept }
        removed = register_hook(stage) { calls << :removed }

        described_class.remove_at_fork(stage, removed)
        snapshot = described_class.snapshot_at_fork_blocks
        described_class.run_at_fork_blocks(stage, snapshot: snapshot)

        expect(calls).to eq(%i[kept])
        expect(removed).to be_a(Proc)
        expect(kept).to be_a(Proc)
      end
    end

    it "is a no-op when the block was never registered" do
      calls = []
      register_hook(:child) { calls << :kept }
      never_registered = proc { calls << :never }

      expect { described_class.remove_at_fork(:child, never_registered) }.to_not raise_error

      snapshot = described_class.snapshot_at_fork_blocks
      described_class.run_at_fork_blocks(:child, snapshot: snapshot)
      expect(calls).to eq(%i[kept])
    end

    it "is a no-op when removing the same block twice" do
      calls = []
      block = register_hook(:child) { calls << :block }

      described_class.remove_at_fork(:child, block)
      expect { described_class.remove_at_fork(:child, block) }.to_not raise_error

      snapshot = described_class.snapshot_at_fork_blocks
      described_class.run_at_fork_blocks(:child, snapshot: snapshot)
      expect(calls).to eq([])
    end

    it "raises ArgumentError for an unknown stage" do
      expect { described_class.remove_at_fork(:nonsense, proc {}) }
        .to raise_error(ArgumentError, /Unsupported stage nonsense/)
    end
  end
end
