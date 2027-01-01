require "spec_helper"
require "datadog/tracing/contrib/analytics_examples"

require "securerandom"
require "set"
require "datadog/tracing/contrib/rails/ext"

require "datadog/tracing/contrib/rails/rails_helper"

RSpec.describe "Rails cache", execute_in_fork: Rails.version.to_i >= 8 do
  include_context "Rails test application"

  before do
    Datadog.configuration.tracing[:active_support][:cache_service] = "rails-cache"
  end

  after do
    Datadog.configuration.tracing[:active_support].reset!
  end

  before { app }

  let(:cache) { Rails.cache }

  let(:key) { "custom-key" }
  let(:multi_keys) { %w[custom-key-1 custom-key-2 custom-key-3] }

  shared_examples "an instrumented cache method" do
    context "disabled at integration level" do
      before { Datadog.configuration.tracing[:active_support].enabled = false }
      after { Datadog.configuration.tracing[:active_support].reset! }

      it "does not instrument" do
        expect { subject }.to_not(change { fetch_spans })
      end
    end

    context "disabled at tracer level" do
      before do
        Datadog.configure do |c|
          c.tracing.enabled = false
        end
      end

      after { Datadog.configuration.tracing.reset! }

      it "does not instrument" do
        expect { subject }.to_not(change { fetch_spans })
      end
    end

    context "with a cache different from Rails' default store" do
      let(:cache) { ActiveSupport::Cache::MemoryStore.new }

      before do
        expect(cache).to_not be_a(Rails.cache.class) # Sanity check that they are different
      end

      it "returns the matching backend type" do
        subject
        expect(spans[0].get_tag("rails.cache.backend")).to eq("memory_store")
      end
    end

    context "with a cache not in the ActiveSupport::Cache:: namespace" do
      let(:cache_class) { stub_const("My::CustomCache", Class.new(ActiveSupport::Cache::MemoryStore)) }
      let(:cache) { cache_class.new }

      it "returns the matching backend type" do
        subject
        expect(spans[0].get_tag("rails.cache.backend")).to eq("custom_cache")
      end
    end

    context "with an unnamespaced cache class" do
      let(:cache_class) { stub_const("CustomCache", Class.new(ActiveSupport::Cache::MemoryStore)) }
      let(:cache) { cache_class.new }

      it "returns the matching backend type" do
        subject
        expect(spans[0].get_tag("rails.cache.backend")).to eq("custom_cache")
      end
    end

    it_behaves_like "measured span for integration", false do
      before { subject }
      let(:span) { spans[0] }
    end
  end

  describe "#read" do
    subject(:read) { cache.read(key) }

    before { cache.write(key, 50) }

    it_behaves_like "an instrumented cache method"

    it do
      expect(read).to eq(50)

      expect(spans).to have(2).items
      get, set = spans
      expect(get.name).to eq("rails.cache")
      expect(get.type).to eq("cache")
      expect(get.resource).to eq("GET")
      expect(get.service).to eq("rails-cache")
      expect(get.get_tag("rails.cache.backend")).to eq("file_store")
      expect(get.get_tag("rails.cache.key")).to eq(key)
      expect(set.name).to eq("rails.cache")

      expect(get.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
        .to eq("active_support")
      expect(get.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
        .to eq("cache")

      expect(set.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
        .to eq("active_support")
      expect(set.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
        .to eq("cache")
    end

    context "when cache_key.enabled is false" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
      end

      it do
        expect(read).to eq(50)

        expect(spans).to have(2).items
        get, = spans
        expect(get.name).to eq("rails.cache")
        expect(get.get_tag("rails.cache.key")).to be_nil
      end
    end
  end

  describe "#read_multi" do
    subject(:read_multi) { cache.read_multi(*multi_keys) }

    before { multi_keys.each { |key| cache.write(key, 50 + key[-1].to_i) } }

    it_behaves_like "an instrumented cache method"

    it do
      expect(read_multi).to eq(multi_keys.zip([51, 52, 53]).to_h)
      expect(spans).to have(1 + multi_keys.size).items
      get = spans[0]
      expect(get.name).to eq("rails.cache")
      expect(get.type).to eq("cache")
      expect(get.resource).to eq("MGET")
      expect(get.service).to eq("rails-cache")
      expect(get.get_tag("rails.cache.backend")).to eq("file_store")
      expect(JSON.parse(get.get_tag("rails.cache.keys"))).to eq(multi_keys)
      expect(get.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
        .to eq("active_support")
      expect(get.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
        .to eq("cache")

      spans[1..-1].each do |set|
        expect(set.name).to eq("rails.cache")
        expect(set.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
          .to eq("active_support")
        expect(set.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
          .to eq("cache")
      end
    end

    context "when cache_key.enabled is false" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
      end

      it do
        expect(read_multi).to eq(multi_keys.zip([51, 52, 53]).to_h)
        expect(spans).to have(1 + multi_keys.size).items
        get = spans[0]
        expect(get.name).to eq("rails.cache")
        expect(get.get_tag("rails.cache.keys")).to be_nil
      end
    end

    context "with a key object whose #== raises when given a String, and a String key with the same cache entry" do
      let(:key_object_class) do
        Struct.new(:cache_key) do
          def ==(other)
            cache_key == other.cache_key
          end
        end
      end
      let(:key_object) { key_object_class.new("shared-key") }

      before { cache.write("shared-key", 50) }

      it "reads both keys" do
        expect(cache.read_multi(key_object, "shared-key")).to eq(key_object => 50, "shared-key" => 50)
      end
    end
  end

  describe "#write" do
    subject(:write) { cache.write(key, 50) }

    it_behaves_like "an instrumented cache method"

    it do
      write
      expect(span.name).to eq("rails.cache")
      expect(span.type).to eq("cache")
      expect(span.resource).to eq("SET")
      expect(span.service).to eq("rails-cache")
      expect(span.get_tag("rails.cache.backend")).to eq("file_store")
      expect(span.get_tag("rails.cache.key")).to eq(key)

      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
        .to eq("active_support")
      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
        .to eq("cache")
    end

    context "when :cache_store config includes the backend" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_store] = ["other_store", "file_store"]
      end

      it "creates a span" do
        write
        expect(span.get_tag("rails.cache.backend")).to eq("file_store")
      end

      context "as a symbol" do
        before do
          Datadog.configuration.tracing[:active_support][:cache_store] = [:file_store]
        end

        it "creates a span" do
          write
          expect(span.get_tag("rails.cache.backend")).to eq("file_store")
        end
      end
    end

    context "when :cache_store config does not include the backend" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_store] = ["other_store"]
      end

      it "creates a span for the non-excluded backend" do
        expect { write }.to_not(change { fetch_spans.size })
      end

      context "with an empty array" do
        before do
          Datadog.configuration.tracing[:active_support][:cache_store] = []
        end

        it "does not create a span" do
          expect { write }.to_not(change { fetch_spans.size })
        end
      end
    end

    context "when :cache_store config is not set" do
      before do
        Datadog.configuration.tracing[:active_support].reset!
      end

      it "creates a span" do
        write
        expect(span.get_tag("rails.cache.backend")).to eq("file_store")
      end
    end

    context "with custom cache_service" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_service] = "service-cache"
      end

      it "uses the proper service name" do
        write
        expect(span.service).to eq("service-cache")
      end
    end

    context "with complex cache key" do
      let(:key) { ["custom-key", %w[x y], user] }
      let(:user) { double("User", cache_key: "User:3") }

      it "expands key using ActiveSupport" do
        write
        expect(span.get_tag("rails.cache.key")).to eq("custom-key/x/y/User:3")
      end
    end

    context "with a cache key object that does not implement #hash" do
      let(:key) do
        Class.new do
          undef_method :hash

          def cache_key
            "unhashable-key"
          end
        end.new
      end

      it "sets the cache key from the object's cache_key" do
        write
        expect(span.get_tag("rails.cache.key")).to eq("unhashable-key")
      end
    end

    context "with a Set cache key" do
      let(:key) { Set["custom-key", "x"] }

      it "sets the cache key expanded from every element" do
        write
        expect(span.get_tag("rails.cache.key")).to eq("custom-key/x")
      end
    end

    context "when cache_key.enabled is false" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
      end

      let(:key) { ["custom-key", %w[x y], user] }
      let(:user) { double("User", cache_key: "User:3") }

      it "does not expand key using ActiveSupport when cache_key.enabled false" do
        write
        expect(span.get_tag("rails.cache.key")).to be_nil
      end
    end
  end

  describe "#write_multi" do
    let(:values) { multi_keys.map { |k| 50 + k[-1].to_i } }

    subject(:write_multi) { cache.write_multi(multi_keys.zip(values).to_h, opt_name: :opt_value) }

    context "when the method is defined" do
      before do
        unless ::ActiveSupport::Cache::Store.public_method_defined?(:write_multi)
          skip "Test is not applicable to this Rails version"
        end
      end

      it_behaves_like "an instrumented cache method"

      it do
        write_multi
        expect(span.name).to eq("rails.cache")
        expect(span.type).to eq("cache")
        expect(span.resource).to eq("MSET")
        expect(span.service).to eq("rails-cache")
        expect(span.get_tag("rails.cache.backend")).to eq("file_store")
        expect(JSON.parse(span.get_tag("rails.cache.keys"))).to eq(multi_keys)

        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
          .to eq("active_support")
        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
          .to eq("cache")
      end

      context "with custom cache_service" do
        before { Datadog.configuration.tracing[:active_support][:cache_service] = "service-cache" }

        it "uses the proper service name" do
          write_multi
          expect(span.service).to eq("service-cache")
        end
      end

      context "with complex cache key" do
        let(:key) { ["custom-key", %w[x y], user] }
        let(:user) { double("User", cache_key: "User:3") }

        it "expands key using ActiveSupport" do
          cache.write_multi(key => 0)
          expect(span.get_tag("rails.cache.keys")).to eq('["custom-key/x/y/User:3"]')
        end
      end

      context "with distinct versioned keys that share a cache entry and compare equal, separated by an unrelated key" do
        let(:versioned_key_class) do
          Struct.new(:cache_key, :cache_key_with_version, :cache_version) do
            def ==(other)
              cache_key == other.cache_key
            end
          end
        end
        let(:first_version) { versioned_key_class.new("versioned-key", "versioned-key-1", "1") }
        let(:second_version) { versioned_key_class.new("versioned-key", "versioned-key-2", "2") }

        it "sets every versioned key on the write span in the order the keys were given" do
          cache.write_multi(first_version => 1, "unrelated-key" => 2, second_version => 3)
          expect(JSON.parse(span.get_tag("rails.cache.keys"))).to eq(["versioned-key-1", "unrelated-key", "versioned-key-2"])
        end
      end

      context "with distinct keys of separate cache entries that expand to the same tag value" do
        it "sets the expanded value of every key on the write span" do
          cache.write_multi({{a: "b"} => 1, ["a", "b"] => 2})
          expect(JSON.parse(span.get_tag("rails.cache.keys"))).to eq(["a/b", "a/b"])
        end
      end

      context "when cache_key.enabled is false" do
        before do
          Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
        end

        it do
          write_multi
          expect(span.name).to eq("rails.cache")
          expect(span.type).to eq("cache")
          expect(span.resource).to eq("MSET")
          expect(span.service).to eq("rails-cache")
          expect(span.get_tag("rails.cache.backend")).to eq("file_store")
          expect(span.get_tag("rails.cache.keys")).to be_nil

          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
            .to eq("active_support")
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
            .to eq("cache")
        end
      end
    end

    context "when the method is not defined" do
      before do
        skip "Test is not applicable to this Rails version" if ::ActiveSupport::Cache::Store.public_method_defined?(:fetch)
      end

      it do
        expect(::ActiveSupport::Cache::Store.ancestors).not_to(
          include(::Datadog::Tracing::Contrib::ActiveSupport::Cache::Instrumentation::Fetch),
        )
      end

      it do
        expect { subject }.to raise_error NoMethodError
      end
    end
  end

  describe "#delete" do
    subject(:delete) { cache.delete(key) }

    it_behaves_like "an instrumented cache method"

    it do
      delete
      expect(span.name).to eq("rails.cache")
      expect(span.type).to eq("cache")
      expect(span.resource).to eq("DELETE")
      expect(span.service).to eq("rails-cache")
      expect(span.get_tag("rails.cache.backend")).to eq("file_store")
      expect(span.get_tag("rails.cache.key")).to eq(key)

      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
        .to eq("active_support")
      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
        .to eq("cache")
    end

    context "when cache_key.enabled is false" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
      end

      it do
        delete
        expect(span.name).to eq("rails.cache")
        expect(span.type).to eq("cache")
        expect(span.resource).to eq("DELETE")
        expect(span.service).to eq("rails-cache")
        expect(span.get_tag("rails.cache.backend")).to eq("file_store")
        expect(span.get_tag("rails.cache.key")).to be_nil

        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
          .to eq("active_support")
        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
          .to eq("cache")
      end
    end
  end

  describe "#fetch" do
    subject(:fetch) { cache.fetch(key) { "default" } }

    it_behaves_like "an instrumented cache method"

    context "with a cache miss" do
      let(:key) { "fetch-miss-key-#{SecureRandom.uuid}" }

      it "sets the cache key on both read and write spans" do
        expect(fetch).to eq("default")

        expect(spans).to have(2).items
        get, set = spans
        expect(get.resource).to eq("GET")
        expect(get.get_tag("rails.cache.key")).to eq(key)
        expect(set.resource).to eq("SET")
        expect(set.get_tag("rails.cache.key")).to eq(key)
      end
    end

    context "with a cache hit" do
      let(:key) { "fetch-hit-key" }

      before { cache.write(key, "cached") }

      it "sets the cache key on the read span" do
        expect(fetch).to eq("cached")

        expect(spans).to have(2).items
        get, _set = spans
        expect(get.resource).to eq("GET")
        expect(get.get_tag("rails.cache.key")).to eq(key)
      end
    end

    context "with exception" do
      subject(:fetch) { cache.fetch("exception") { raise "oops" } }

      it do
        expect { fetch }.to raise_error(StandardError)

        expect(span.name).to eq("rails.cache")
        expect(span.type).to eq("cache")
        expect(span.resource).to eq("GET")
        expect(span.service).to eq("rails-cache")
        expect(span.get_tag("rails.cache.backend")).to eq("file_store")
        expect(span.get_tag("rails.cache.key")).to eq("exception")
        expect(span.get_tag("error.type")).to eq("RuntimeError")
        expect(span.get_tag("error.message")).to eq("oops")

        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
          .to eq("active_support")
        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
          .to eq("cache")
      end
    end

    context "when cache_key.enabled is false" do
      before do
        Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
      end

      subject(:fetch) { cache.fetch("exception") { raise "oops" } }

      it do
        expect { fetch }.to raise_error(StandardError)

        expect(span.name).to eq("rails.cache")
        expect(span.type).to eq("cache")
        expect(span.resource).to eq("GET")
        expect(span.service).to eq("rails-cache")
        expect(span.get_tag("rails.cache.backend")).to eq("file_store")
        expect(span.get_tag("rails.cache.key")).to be_nil
        expect(span.get_tag("error.type")).to eq("RuntimeError")
        expect(span.get_tag("error.message")).to eq("oops")

        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
          .to eq("active_support")
        expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
          .to eq("cache")
      end
    end
  end

  describe "#fetch_multi" do
    subject(:fetch_multi) { cache.fetch_multi(*multi_keys, expires_in: 42) { |key| 50 + key[-1].to_i } }

    context "when the method is defined" do
      before do
        unless ::ActiveSupport::Cache::Store.public_method_defined?(:fetch_multi)
          skip "Test is not applicable to this Rails version"
        end
      end

      it_behaves_like "an instrumented cache method"

      context "when the store defines #write_multi" do
        before do
          unless ::ActiveSupport::Cache::Store.public_method_defined?(:write_multi)
            skip "Test is not applicable to this Rails version"
          end
        end

        context "with all keys missing" do
          let(:multi_keys) { %w[fetch-multi-miss-1 fetch-multi-miss-2 fetch-multi-miss-3].map { |k| "#{SecureRandom.uuid}-#{k}" } }

          it "sets the cache keys on both read and write spans" do
            expect(fetch_multi).to eq(multi_keys.zip([51, 52, 53]).to_h)

            expect(spans).to have(2).items
            mget, mset = spans
            expect(mget.resource).to eq("MGET")
            expect(JSON.parse(mget.get_tag("rails.cache.keys"))).to eq(multi_keys)
            expect(mset.resource).to eq("MSET")
            expect(JSON.parse(mset.get_tag("rails.cache.keys"))).to eq(multi_keys)
          end
        end

        context "with a subset of keys missing" do
          let(:multi_keys) { %w[fetch-multi-part-1 fetch-multi-part-2 fetch-multi-part-3].map { |k| "#{SecureRandom.uuid}-#{k}" } }

          before { cache.write(multi_keys[0], 51) }

          it "sets every requested key on the read span and only the missing keys on the write span" do
            expect(fetch_multi).to eq(multi_keys.zip([51, 52, 53]).to_h)

            expect(spans).to have(3).items
            mget, mset, _set = spans
            expect(mget.resource).to eq("MGET")
            expect(JSON.parse(mget.get_tag("rails.cache.keys"))).to eq(multi_keys)
            expect(mset.resource).to eq("MSET")
            expect(JSON.parse(mset.get_tag("rails.cache.keys"))).to eq(multi_keys.drop(1))
          end
        end

        context "with all keys missing and a namespace whose value changes while the missing values are computed" do
          subject(:fetch_multi) do
            namespace = "read-namespace"
            cache.fetch_multi(*multi_keys, namespace: -> { namespace }) do |key|
              namespace = "write-namespace"
              key
            end
          end

          let(:multi_keys) { %w[fetch-multi-namespace-1 fetch-multi-namespace-2].map { |k| "#{SecureRandom.uuid}-#{k}" } }

          it "sets each missing key once on the write span" do
            fetch_multi

            expect(spans).to have(2).items
            _mget, mset = spans
            expect(mset.resource).to eq("MSET")
            expect(JSON.parse(mset.get_tag("rails.cache.keys"))).to eq(multi_keys)
          end
        end
      end

      context "with exception" do
        subject(:fetch_multi) { cache.fetch_multi("exception", "another", "one") { raise "oops" } }

        it do
          expect { fetch_multi }.to raise_error(StandardError)
          expect(span.name).to eq("rails.cache")
          expect(span.type).to eq("cache")
          expect(span.resource).to eq("MGET")
          expect(span.service).to eq("rails-cache")
          expect(span.get_tag("rails.cache.backend")).to eq("file_store")
          expect(span.get_tag("rails.cache.keys")).to eq('["exception", "another", "one"]')
          expect(span.get_tag("error.type")).to eq("RuntimeError")
          expect(span.get_tag("error.message")).to eq("oops")

          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
            .to eq("active_support")
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
            .to eq("cache")
        end
      end

      context "with exception and when cache_key.enabled is false" do
        before do
          Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
        end
        subject(:fetch_multi) { cache.fetch_multi("exception", "another", "one") { raise "oops" } }

        it do
          expect { fetch_multi }.to raise_error(StandardError)
          expect(span.name).to eq("rails.cache")
          expect(span.type).to eq("cache")
          expect(span.resource).to eq("MGET")
          expect(span.service).to eq("rails-cache")
          expect(span.get_tag("rails.cache.backend")).to eq("file_store")
          expect(span.get_tag("rails.cache.keys")).to be_nil
          expect(span.get_tag("error.type")).to eq("RuntimeError")
          expect(span.get_tag("error.message")).to eq("oops")

          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
            .to eq("active_support")
          expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
            .to eq("cache")
        end
      end
    end

    context "when the method is not defined" do
      before do
        if ::ActiveSupport::Cache::Store.public_method_defined?(:fetch_multi)
          skip "Test is not applicable to this Rails version"
        end
      end

      it do
        expect(::ActiveSupport::Cache::Store.ancestors).not_to(
          include(::Datadog::Tracing::Contrib::ActiveSupport::Cache::Instrumentation::FetchMulti),
        )
      end

      it do
        expect { subject }.to raise_error NoMethodError
      end
    end
  end

  context "with very large cache key" do
    it "truncates key too large" do
      max_key_size = Datadog::Tracing::Contrib::ActiveSupport::Ext::QUANTIZE_CACHE_MAX_KEY_SIZE
      large_key = "".ljust(max_key_size * 2, SecureRandom.hex)
      cache.write(large_key, "foobar")

      expect(large_key.size).to be > max_key_size
      expect(span.name).to eq("rails.cache")
      expect(span.get_tag("rails.cache.key")).to have(max_key_size).items
      expect(span.get_tag("rails.cache.key")).to end_with("...")

      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
        .to eq("active_support")
      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
        .to eq("cache")
    end
  end

  context "with very large cache key and when cache_key.enabled is false" do
    before do
      Datadog.configuration.tracing[:active_support][:cache_key].enabled = false
    end
    it "truncates key too large" do
      max_key_size = Datadog::Tracing::Contrib::ActiveSupport::Ext::QUANTIZE_CACHE_MAX_KEY_SIZE
      large_key = "".ljust(max_key_size * 2, SecureRandom.hex)
      cache.write(large_key, "foobar")

      expect(large_key.size).to be > max_key_size
      expect(span.name).to eq("rails.cache")
      expect(span.get_tag("rails.cache.key")).to be_nil

      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_COMPONENT))
        .to eq("active_support")
      expect(span.get_tag(Datadog::Tracing::Metadata::Ext::TAG_OPERATION))
        .to eq("cache")
    end
  end
end
