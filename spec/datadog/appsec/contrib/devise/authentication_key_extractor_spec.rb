# frozen_string_literal: true

require "devise"
require "datadog/appsec/spec_helper"
require "datadog/appsec/contrib/devise/authentication_key_extractor"

RSpec.describe Datadog::AppSec::Contrib::Devise::AuthenticationKeyExtractor do
  describe ".extract_login_key" do
    it "returns the first key of an Array" do
      resource_class = double("User", authentication_keys: [:username, :subdomain])

      expect(described_class.extract_login_key(resource_class)).to eq(:username)
    end

    it "returns the first required key of a Hash" do
      resource_class = double("User", authentication_keys: {email: false, username: true})

      expect(described_class.extract_login_key(resource_class)).to eq(:username)
    end

    it "returns the first key of a Hash when all keys are optional" do
      resource_class = double("User", authentication_keys: {email: false, username: false})

      expect(described_class.extract_login_key(resource_class)).to eq(:email)
    end

    it "returns the first key of a strategy that overrides authentication keys" do
      strategy_class = Class.new(Devise::Strategies::Authenticatable) do
        private

        def authentication_keys
          [:username]
        end
      end

      expect(described_class.extract_login_key(strategy_class.new({}))).to eq(:username)
    end

    it "returns nil when there are no keys" do
      resource_class = double("User", authentication_keys: [])

      expect(described_class.extract_login_key(resource_class)).to be_nil
    end
  end
end
