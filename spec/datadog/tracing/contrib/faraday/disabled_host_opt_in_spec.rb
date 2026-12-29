require "open3"
require "rbconfig"

# Faraday patching is process-global and cannot be undone, so each scenario runs in a
# fresh Ruby process where Faraday starts out unpatched.
RSpec.describe "Faraday host-scoped opt-in while disabled by default" do
  def run_scenario(scenario)
    script = <<~'RUBY'
      require "faraday"
      require "datadog"
      require "datadog/auto_instrument"

      case ENV["SCENARIO"]
      when "host_opt_in"
        Datadog.configure { |c| c.tracing.instrument :faraday, describes: /api\.example/, enabled: true }
      when "default_opt_in"
        Datadog.configure { |c| c.tracing.instrument :faraday, enabled: true }
      end

      faraday = Datadog.registry[:faraday]
      spans = []
      tracer = Datadog::Tracing.send(:tracer)
      writer = Object.new
      writer.define_singleton_method(:write) { |trace| spans.concat(trace.spans) }
      writer.define_singleton_method(:stop) { nil }
      tracer.instance_variable_set(:@writer, writer)

      stubs = Faraday::Adapter::Test::Stubs.new do |stub|
        stub.get("/x") { [200, {}, "ok"] }
        stub.get("/y") { [200, {}, "ok"] }
      end

      [["http://api.example.com", "/x"], ["http://other.example.org", "/y"]].each do |url, path|
        Faraday.new(url) { |f| f.adapter :test, stubs }.get(path)
      end

      hosts = spans.map { |s| s.get_tag("out.host") }
      puts "RESULT patched=#{faraday.patcher.patched?} default_enabled=#{faraday.default_configuration.enabled} spans=#{hosts.inspect}"
    RUBY

    out, status = Open3.capture2e(
      {
        "DD_TRACE_FARADAY_ENABLED" => "false",
        "DD_TRACE_TELEMETRY_ENABLED" => "false",
        "SCENARIO" => scenario,
      },
      RbConfig.ruby,
      "-Ilib",
      "-e",
      script,
      chdir: File.expand_path("../../../../..", __dir__),
    )
    unless status.success?
      raise "scenario #{scenario} failed:
#{out}"
    end

    out.lines.find { |l| l.start_with?("RESULT") }.to_s.strip
  end

  it "patches Faraday and traces only the matching host for a host-scoped enabled: true" do
    expect(run_scenario("host_opt_in")).to eq('RESULT patched=true default_enabled=false spans=["api.example.com"]')
  end

  it "still re-enables and traces Faraday for a plain enabled: true" do
    expect(run_scenario("default_opt_in"))
      .to eq('RESULT patched=true default_enabled=true spans=["api.example.com", "other.example.org"]')
  end
end
