require "bundler"
require "digest"
require "rubygems/remote_fetcher"
require "uri"

class LockfileEdit
  def initialize(name, version, requirement: nil)
    @name = name
    @version = Gem::Version.new(version).to_s
    @requirement = requirement
    @checksums = {}
  end

  def call(paths = Dir.glob("gemfiles/*.gemfile.lock"))
    updates = paths.each_with_object({}) do |path, changes|
      content = File.read(path)
      edited = edit(content)
      changes[path] = edited unless edited == content
    end

    updates.each do |path, content|
      File.write(path, content)
      puts "Updated #{path}"
    end
  end

  private

  def edit(content)
    specs = Bundler::LockfileParser.new(content).specs
      .select { |spec| spec.name == @name }
      .each_with_object({}) do |spec, result|
        platform = spec.platform.to_s
        suffix = (platform == "ruby") ? "" : "-#{platform}"
        result["#{spec.version}#{suffix}"] = [spec.source, suffix]
      end
    return content if specs.empty?

    section = nil
    name = Regexp.escape(@name)
    content.each_line.map do |line|
      section = line.strip if line.match?(/\A[A-Z][A-Z ]*\n?\z/)

      if section == "CHECKSUMS"
        line.sub(/\A  #{name} \(([^)]+)\)( sha256=[0-9a-f]+)?$/) do
          source, suffix = specs.fetch($1)
          checksum = $2
          version = "#{@version}#{suffix}"
          checksum = " sha256=#{checksum_for(source, version)}" if checksum
          "  #{@name} (#{version})#{checksum}"
        end
      elsif @requirement && ((section == "PATH" && line.match?(/\A      #{name}(?: \([^)]+\))?$/)) ||
          (section == "DEPENDENCIES" && line.match?(/\A  #{name}(?: \([^)]+\))?!?$/)))
        line.sub(/#{name}(?: \([^)]+\))?/) { "#{@name} (#{@requirement})" }
      else
        line.sub(/\A    #{name} \(([^)]+)\)$/) do
          _, suffix = specs.fetch($1)
          "    #{@name} (#{@version}#{suffix})"
        end
      end
    end.join
  end

  def checksum_for(source, version)
    unless source.is_a?(Bundler::Source::Rubygems) && source.remotes.one?
      raise "Expected one RubyGems source for #{@name}"
    end

    uri = "#{source.remotes.first.to_s.sub(%r{/\z}, "")}/gems/#{@name}-#{version}.gem"
    @checksums[uri] ||= Digest::SHA256.hexdigest(Gem::RemoteFetcher.fetcher.fetch_path(URI(uri)))
  end
end
