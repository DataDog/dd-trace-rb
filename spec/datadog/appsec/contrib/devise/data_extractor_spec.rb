# frozen_string_literal: true

require "devise"
require "datadog/appsec/spec_helper"

RSpec.describe Datadog::AppSec::Contrib::Devise::DataExtractor do
  before { allow(Devise).to receive(:mappings).and_return(mappings) }

  let(:mappings) do
    {user: instance_double(Devise::Mapping, name: :user, class_name: "User")}
  end

  describe "#extract_id" do
    context "when there is more that single user model" do
      let(:extractor) { described_class.new(mode: "identification", login_key: :email) }
      let(:mappings) do
        {
          user: instance_double(Devise::Mapping, name: :user, class_name: "User"),
          admin: instance_double(Devise::Mapping, name: :admin, class_name: "Admin"),
        }
      end

      it "returns prefixed id for matching mapping" do
        user = double(id: 1, class: double(name: "User"))
        admin = double(id: 1, class: double(name: "Admin"))

        expect(extractor.extract_id(user)).to eq("user:1")
        expect(extractor.extract_id(admin)).to eq("admin:1")
      end

      it "returns non-prefixed id for unknown mapping" do
        expect(extractor.extract_id(double("User", id: 1))).to eq("1")
        expect(extractor.extract_id(id: 1)).to eq("1")
      end

      it "returns nil when object is an empty hash" do
        expect(extractor.extract_id({})).to be_nil
      end

      it "returns nil when object is nil" do
        expect(extractor.extract_id(nil)).to be_nil
      end

      it "returns prefixed id when object has both id and uuid methods" do
        user = double(id: 1, uuid: 2, class: double(name: "User"))
        expect(extractor.extract_id(user)).to eq("user:1")
      end

      it "returns nil when object has class but no id or uuid" do
        user = double(class: double(name: "User"))
        expect(extractor.extract_id(user)).to be_nil
      end

      it "returns non-prefixed id when class does not match any mapping" do
        unknown = double(id: 1, class: double(name: "Unknown"))
        expect(extractor.extract_id(unknown)).to eq("1")
      end

      it "returns nil when hash has class_name but no id" do
        expect(extractor.extract_id(class: double(name: "User"))).to be_nil
      end

      it "returns nil instead of a prefixed id when the id is empty" do
        expect(extractor.extract_id(double(id: "", class: double(name: "User")))).to be_nil
      end
    end

    context "when mode is set to identification" do
      let(:extractor) { described_class.new(mode: "identification", login_key: :email) }

      it "returns id from a hash containing id or uuid keys" do
        expect(extractor.extract_id(id: 1)).to eq("1")
        expect(extractor.extract_id("id" => 2)).to eq("2")
        expect(extractor.extract_id(uuid: 3)).to eq("3")
        expect(extractor.extract_id("uuid" => 4)).to eq("4")
      end

      it "returns id from hash and gives priority to id over uuid" do
        expect(extractor.extract_id(uuid: 1, id: 2)).to eq("2")
        expect(extractor.extract_id("uuid" => 1, "id" => 2)).to eq("2")
      end

      it "returns id from hash with mixed key types and priorities" do
        expect(extractor.extract_id(:uuid => 1, "id" => 2)).to eq("2")
        expect(extractor.extract_id("uuid" => 1, :id => 2)).to eq("2")
      end

      it "returns nil if none of the possible keys are present" do
        expect(extractor.extract_id({})).to be_nil
      end

      it "returns id from an object responding to id or uuid methods" do
        expect(extractor.extract_id(double("User", id: 1))).to eq("1")
        expect(extractor.extract_id(double("User", uuid: 2))).to eq("2")
      end

      it "returns id from an object and gives priority to id over methods" do
        expect(extractor.extract_id(double("User", id: 1, uuid: 2))).to eq("1")
      end

      it "returns nil if object does not respond to id or uuid methods" do
        expect(extractor.extract_id(double("User"))).to be_nil
      end
    end

    context "when mode is set to anonymization" do
      let(:extractor) { described_class.new(mode: "anonymization", login_key: :email) }

      it "returns nil instead of an anonymized id when the id is empty" do
        expect(extractor.extract_id(id: "")).to be_nil
      end

      it "returns anonymized id from a hash containing id or uuid keys" do
        expect(extractor.extract_id(id: 1)).to match(/anon_[a-z0-9]{32}/)
        expect(extractor.extract_id("id" => 2)).to match(/anon_[a-z0-9]{32}/)
        expect(extractor.extract_id(uuid: 3)).to match(/anon_[a-z0-9]{32}/)
        expect(extractor.extract_id("uuid" => 4)).to match(/anon_[a-z0-9]{32}/)
        expect(extractor.extract_id(:uuid => 1, "id" => 2)).to match(/anon_[a-z0-9]{32}/)
      end

      it "returns nil if none of the possible keys are present" do
        expect(extractor.extract_id({})).to be_nil
      end
    end
  end

  describe "#extract_login" do
    context "when mode is set to identification" do
      let(:extractor) { described_class.new(mode: "identification", login_key: :username) }

      it "returns login from the login key reader" do
        expect(extractor.extract_login(double("User", username: "dotcom", email: "ex@mple.com"))).to eq("dotcom")
      end

      it "returns login from a reader that collides with a Hash method" do
        extractor = described_class.new(mode: "identification", login_key: :key)

        expect(extractor.extract_login(double("User", key: "dotcom"))).to eq("dotcom")
      end

      it "returns nil if resource does not respond to the login key reader" do
        expect(extractor.extract_login(double("User", email: "ex@mple.com"))).to be_nil
      end

      it "returns nil when the login is empty" do
        expect(extractor.extract_login(double("User", username: "", email: "ex@mple.com"))).to be_nil
      end

      it "returns nil when there is no login key" do
        extractor = described_class.new(mode: "identification", login_key: nil)

        expect(extractor.extract_login(double("User", username: "dotcom"))).to be_nil
      end

      it "returns nil when resource is nil" do
        expect(extractor.extract_login(nil)).to be_nil
      end
    end

    context "when mode is set to anonymization" do
      let(:extractor) { described_class.new(mode: "anonymization", login_key: :email) }

      it "returns anonymized login from the login key reader" do
        expect(extractor.extract_login(double("User", email: "ex@mple.com"))).to match(/anon_[a-z0-9]{32}/)
      end

      it "returns nil when the login is empty" do
        expect(extractor.extract_login(double("User", email: ""))).to be_nil
      end

      it "returns nil when resource is nil" do
        expect(extractor.extract_login(nil)).to be_nil
      end
    end
  end

  describe "#extract_login_from_params" do
    context "when mode is set to identification" do
      let(:extractor) { described_class.new(mode: "identification", login_key: :username) }

      it "returns login under the login key" do
        expect(extractor.extract_login_from_params(username: "dotcom")).to eq("dotcom")
        expect(extractor.extract_login_from_params("username" => "dotcom")).to eq("dotcom")
      end

      it "returns login under the login key and ignores other identifiers" do
        expect(extractor.extract_login_from_params(username: "dotcom", email: "ex@mple.com")).to eq("dotcom")
        expect(extractor.extract_login_from_params(email: "ex@mple.com")).to be_nil
      end

      it "returns login under a login key that collides with a Hash method" do
        extractor = described_class.new(mode: "identification", login_key: :key)

        expect(extractor.extract_login_from_params(key: "dotcom")).to eq("dotcom")
      end

      it "returns nil when the login is empty" do
        expect(extractor.extract_login_from_params(username: "", email: "ex@mple.com")).to be_nil
      end

      it "returns nil if the login key is not present" do
        expect(extractor.extract_login_from_params({})).to be_nil
      end

      it "returns nil when there is no login key" do
        extractor = described_class.new(mode: "identification", login_key: nil)

        expect(extractor.extract_login_from_params(username: "dotcom")).to be_nil
      end

      it "returns nil when params are nil" do
        expect(extractor.extract_login_from_params(nil)).to be_nil
      end
    end

    context "when mode is set to anonymization" do
      let(:extractor) { described_class.new(mode: "anonymization", login_key: :email) }

      it "returns anonymized login under the login key" do
        expect(extractor.extract_login_from_params(email: "ex@mple.com")).to match(/anon_[a-z0-9]{32}/)
        expect(extractor.extract_login_from_params("email" => "ex@mple.com")).to match(/anon_[a-z0-9]{32}/)
      end

      it "returns nil when the login is empty" do
        expect(extractor.extract_login_from_params(email: "")).to be_nil
      end

      it "returns nil if the login key is not present" do
        expect(extractor.extract_login_from_params({})).to be_nil
      end

      it "returns consistent anonymization for same input" do
        anon_login_1 = extractor.extract_login_from_params(email: "test@example.com")
        anon_login_2 = extractor.extract_login_from_params(email: "test@example.com")
        anon_login_3 = extractor.extract_login_from_params(email: "different@example.com")

        expect(anon_login_1).to eq(anon_login_2)
        expect(anon_login_1).not_to eq(anon_login_3)
      end

      it "returns nil when params are nil" do
        expect(extractor.extract_login_from_params(nil)).to be_nil
      end
    end
  end
end
