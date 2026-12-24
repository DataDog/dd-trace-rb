# frozen_string_literal: true

require "datadog/tracing/contrib/support/spec_helper"
require "datadog/appsec/spec_helper"
require "rack/test"

require "datadog/kit/appsec/events"
require "action_controller/railtie"
require "active_record"
require "sqlite3"
require "devise"

RSpec.describe "Devise auto login and signup events tracking" do
  include Rack::Test::Methods
  include Warden::Test::Helpers

  before do
    # NOTE: By doing this we are emulating the initial load of the devise rails
    #       engine for every test case. It will install the required middleware.
    #       WARNING: This is a hack!
    Devise.send(:remove_const, :Engine)
    load File.join(Gem.loaded_specs["devise"].full_gem_path, "lib/devise/rails.rb")

    Devise.setup do |config|
      config.secret_key = "test-secret-key"

      require "devise/orm/active_record"

      config.sign_out_via = :delete
      config.responder.error_status = :unprocessable_entity
      config.responder.redirect_status = :see_other
      config.sign_out_all_scopes = false
      config.parent_controller = "TestApplicationController"
      config.paranoid = true
      config.stretches = 1
      config.password_length = 6..8
      config.http_authenticatable = true
    end

    # app/models
    user_model

    stub_const("TestApplicationController", Class.new(ActionController::Base)).class_eval do
      before_action :configure_permitted_parameters, if: :devise_controller?

      def configure_permitted_parameters
        devise_parameter_sanitizer.permit(:sign_up) do |user|
          user.permit(:username, :email, :password, :password_confirmation)
        end
      end
    end

    # NOTE: Unfortunately, can't figure out why devise receives 3 times `finalize!`
    #       of the RouteSet patch, hence it's bypassed with below hack.
    #       The order of hacks matters!
    allow(Devise).to receive(:regenerate_helpers!)

    # Rails app
    # NOTE: https://github.com/heartcombo/devise/blob/fec67f98f26fcd9a79072e4581b1bd40d0c7fa1d/guides/bug_report_templates/integration_test.rb#L43-L57
    app = Class.new(Rails::Application) do
      config.root = __dir__
      config.secret_key_base = "test-secret-key-base"
      config.action_dispatch.show_exceptions = :rescuable
      config.hosts.clear
      config.eager_load = false
      config.consider_all_requests_local = true
      # NOTE: For debugging replace with $stdout
      config.logger = Rails.logger = Logger.new(StringIO.new)

      config.file_watcher = Class.new(ActiveSupport::FileUpdateChecker) do
        def initialize(files, dirs = {}, &block)
          dirs = dirs.delete("") if dirs.include?("")

          super
        end
      end
    end

    stub_const("TestRails::Application", app)

    Datadog.configure do |config|
      config.tracing.enabled = true
      config.tracing.instrument :rails
      config.tracing.instrument :http

      config.appsec.enabled = true
      config.appsec.instrument :rails
      config.appsec.instrument :devise
      config.appsec.auto_user_instrumentation.mode = "identification"

      config.remote.enabled = false
    end

    app.initialize!
    app.routes.draw do
      devise_for :users, controllers: {sessions: "test_sessions"}
      get "/private" => "private#index"
    end

    # NOTE: Unfortunately, can't figure out why devise receives 3 times `finalize!`
    #       of the RouteSet patch, hence it's bypassed with below hack.
    #       The order of hacks matters!
    Devise.class_variable_set(:@@warden_configured, nil) # rubocop:disable Style/ClassVars
    Devise.configure_warden!

    # app/controllers
    sessions_controller
    stub_const("PrivateController", Class.new(ActionController::Base)).class_eval do
      before_action :authenticate_user!

      def index
        respond_to do |format|
          format.html { render plain: "This is private page" }
        end
      end
    end

    allow(Rails).to receive(:application).and_return(app)
    allow(Datadog::AppSec::Instrumentation).to receive(:gateway).and_return(gateway)

    # NOTE: Don't reach the agent in any way
    allow_any_instance_of(Datadog::Tracing::Transport::HTTP::Client).to receive(:send_request)
    allow_any_instance_of(Datadog::Tracing::Transport::Traces::Transport).to receive(:native_events_supported?)
      .and_return(true)
  end

  after do
    clear_traces!

    Datadog.configuration.reset!
    Datadog.registry[:rack].reset_configuration!

    ActiveSupport::Dependencies.clear if Rails.application
    ActiveSupport::Dependencies.autoload_paths = []
    ActiveSupport::Dependencies.autoload_once_paths = []
    ActiveSupport::Dependencies._eager_load_paths = Set.new
    ActiveSupport::Dependencies._autoloaded_tracked_classes = Set.new

    # rubocop:disable Style/ClassVars
    Rails::Railtie::Configuration.class_variable_set(:@@eager_load_namespaces, nil)
    Rails::Railtie::Configuration.class_variable_set(:@@watchable_files, nil)
    Rails::Railtie::Configuration.class_variable_set(:@@watchable_dirs, nil)
    Rails::Railtie::Configuration.class_variable_set(:@@app_generators, nil)
    Rails::Railtie::Configuration.class_variable_set(:@@to_prepare_blocks, nil)
    Rails::Railtie::Configuration.class_variable_set(:@@app_middleware, nil)
    Devise.class_variable_set(:@@mappings, {})
    Devise.class_variable_set(:@@warden_configured, nil)
    # rubocop:enable Style/ClassVars

    # Remove Rails caches
    Rails.app_class = nil
    Rails.cache = nil
  end

  let(:sessions_controller) do
    stub_const("TestSessionsController", Class.new(Devise::SessionsController)).class_eval do
      def new
        render plain: "<login-form>"
      end
    end
  end

  let(:user_model) do
    stub_const("User", Class.new(ActiveRecord::Base)).tap do |klass|
      klass.establish_connection({adapter: "sqlite3", database: ":memory:"})
      klass.connection.create_table "users", force: :cascade do |t|
        t.string :username, null: false
        t.string :email, default: "", null: false
        t.string :encrypted_password, default: "", null: false
      end

      klass.class_eval do
        devise :database_authenticatable, :registerable, :validatable
      end

      # prevent internal sql requests from showing up
      klass.count
    end
  end

  let(:gateway) { Datadog::AppSec::Instrumentation::Gateway.new }
  let(:http_service_entry_span) { spans.find { |s| s.name == "rack.request" } }
  let(:http_service_entry_trace) { traces.find { |t| t.id == http_service_entry_span.trace_id } }

  let(:response) { last_response }
  let(:app) { Rails.application }

  context "when user successfully logging in" do
    before do
      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456")

      post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}})
    end

    it "tracks successful login event" do
      expect(response).to be_redirect
      expect(response.location).to eq("http://example.org/")

      expect(http_service_entry_trace.sampling_priority).to eq(Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP)

      expect(http_service_entry_span.tags).to include(
        "usr.id" => "1",
        "appsec.events.users.login.success.track" => "true",
        "appsec.events.users.login.success.usr.login" => "john.doe@example.com",
        "_dd.appsec.events.users.login.success.auto.mode" => "identification",
        "_dd.appsec.usr.login" => "john.doe@example.com",
        "_dd.appsec.usr.id" => "1",
      )
    end
  end

  context "when user successfully logging in and ID is unavailable" do
    before do
      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456")

      allow(User).to receive(:find_for_database_authentication)
        .and_return(User.build(email: "john.doe@example.com", password: "123456"))

      post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}})
    end

    it "tracks successful login event" do
      expect(response).to be_redirect
      expect(response.location).to eq("http://example.org/")

      expect(http_service_entry_trace.sampling_priority).to eq(Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP)

      expect(http_service_entry_span.tags).to include(
        "appsec.events.users.login.success.track" => "true",
        "appsec.events.users.login.success.usr.login" => "john.doe@example.com",
        "_dd.appsec.events.users.login.success.auto.mode" => "identification",
        "_dd.appsec.usr.login" => "john.doe@example.com",
      )

      expect(http_service_entry_span.tags).not_to have_key("usr.id")
      expect(http_service_entry_span.tags).not_to have_key("_dd.appsec.usr.id")
    end
  end

  context "when user request page via HTTP-based authentication" do
    before do
      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456")

      basic_authorize("john.doe@example.com", "123456")
      get("/private")
    end

    it "tracks successful login event" do
      expect(response).to be_ok
      expect(response.body).to eq("This is private page")

      expect(http_service_entry_trace.sampling_priority).to eq(Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP)

      expect(http_service_entry_span.tags).to include(
        "usr.id" => "1",
        "appsec.events.users.login.success.track" => "true",
        "appsec.events.users.login.success.usr.login" => "john.doe@example.com",
        "_dd.appsec.events.users.login.success.auto.mode" => "identification",
        "_dd.appsec.usr.login" => "john.doe@example.com",
        "_dd.appsec.usr.id" => "1",
      )
    end
  end

  context "when user successfully logging in via remember me functionality" do
    before do
      user = User.create!(
        username: "JohnDoe",
        email: "john.doe@example.com",
        password: "123456",
        remembered_at: Time.now,
        remember_created_at: Time.now - 60,
      )

      signed_cookies = ActionDispatch::Request.new(Rails.application.env_config.deep_dup).cookie_jar
      signed_cookies["remember_user_token"] = User.serialize_into_cookie(user)

      allow_any_instance_of(ActionDispatch::Cookies::CookieJar).to receive(:signed)
        .and_return(signed_cookies)

      get("/private")
    end

    let(:user_model) do
      stub_const("User", Class.new(ActiveRecord::Base)).tap do |klass|
        klass.establish_connection({adapter: "sqlite3", database: ":memory:"})
        klass.connection.create_table "users", force: :cascade do |t|
          t.string :username, null: false
          t.string :email, default: "", null: false
          t.string :encrypted_password, default: "", null: false
          t.datetime :remembered_at
          t.datetime :remember_created_at
        end

        klass.class_eval do
          devise :database_authenticatable, :registerable, :validatable, :rememberable
        end

        # prevent internal sql requests from showing up
        klass.count
      end
    end

    it "does not track successful login event" do
      expect(response).to be_ok
      expect(response.body).to eq("This is private page")

      expect(http_service_entry_span.tags).not_to have_key("appsec.events.users.login.success.track")
      expect(http_service_entry_span.tags).not_to have_key("appsec.events.users.login.failure.track")
    end
  end

  context "when user successfully logging in and customer uses SDK to track successful login" do
    before do
      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456")

      post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}})
    end

    let(:sessions_controller) do
      stub_const("TestSessionsController", Class.new(Devise::SessionsController)).class_eval do
        def new
          render plain: "<login-form>"
        end

        def create
          Datadog::Kit::AppSec::Events.track_login_success(
            Datadog::Tracing.active_trace,
            Datadog::Tracing.active_span,
            user: {id: "42"},
            "usr.login": "hello@gmail.com",
          )

          super
        end
      end
    end

    it "tracks successful login event with SDK overrides" do
      expect(response).to be_redirect
      expect(response.location).to eq("http://example.org/")

      expect(http_service_entry_trace.sampling_priority).to eq(Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP)

      expect(http_service_entry_span.tags).to include(
        "usr.id" => "42",
        "appsec.events.users.login.success.track" => "true",
        "appsec.events.users.login.success.usr.login" => "hello@gmail.com",
        "_dd.appsec.events.users.login.success.sdk" => "true",
        "_dd.appsec.events.users.login.success.auto.mode" => "identification",
        "_dd.appsec.usr.login" => "john.doe@example.com",
        "_dd.appsec.usr.id" => "1",
      )
    end
  end

  context "when user unsuccessfully logging because such user does not exist" do
    before { post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}}) }

    it "tracks login failure event" do
      expect(response).to be_unprocessable
      expect(response.body).to match(%r{<login-form>})

      expect(http_service_entry_trace.sampling_priority).to eq(Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP)

      expect(http_service_entry_span.tags).to include(
        "appsec.events.users.login.failure.track" => "true",
        "appsec.events.users.login.failure.usr.exists" => "false",
        "appsec.events.users.login.failure.usr.login" => "john.doe@example.com",
        "_dd.appsec.usr.login" => "john.doe@example.com",
        "_dd.appsec.events.users.login.failure.auto.mode" => "identification",
      )
    end
  end

  context "when user fails to log in" do
    before { Datadog::AppSec::Monitor::Gateway::Watcher.watch_identity_events(gateway) }

    it "evaluates the user login and the login failure business logic address" do
      evaluated_data = []
      allow_any_instance_of(Datadog::AppSec::Context).to receive(:run_waf)
        .and_wrap_original do |original, data, *args|
          evaluated_data << data
          original.call(data, *args)
        end

      post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}})

      expect(response).to be_unprocessable
      expect(evaluated_data).to include(
        {"usr.login" => "john.doe@example.com", "server.business_logic.users.login.failure" => "invalid"},
      )
    end
  end

  context "when user fails to log in with a custom authentication key" do
    before do
      Datadog::AppSec::Monitor::Gateway::Watcher.watch_identity_events(gateway)

      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456")
    end

    let(:user_model) do
      stub_const("User", Class.new(ActiveRecord::Base)).tap do |klass|
        klass.establish_connection({adapter: "sqlite3", database: ":memory:"})
        klass.connection.create_table "users", force: :cascade do |t|
          t.string :username, null: false
          t.string :email, default: "", null: false
          t.string :encrypted_password, default: "", null: false
        end

        klass.class_eval do
          devise :database_authenticatable, :registerable, :validatable, authentication_keys: [:username]
        end

        # prevent internal sql requests from showing up
        klass.count
      end
    end

    it "uses the attempted value of the authentication key as the user login" do
      evaluated_data = []
      allow_any_instance_of(Datadog::AppSec::Context).to receive(:run_waf)
        .and_wrap_original do |original, data, *args|
          evaluated_data << data
          original.call(data, *args)
        end

      post("/users/sign_in", {user: {username: "JohnDoe", password: "wrong"}})

      expect(response).to be_unprocessable
      expect(http_service_entry_span.tags).to include("appsec.events.users.login.failure.usr.login" => "JohnDoe")
      expect(evaluated_data).to include(
        {"usr.login" => "JohnDoe", "server.business_logic.users.login.failure" => "invalid"},
      )
    end
  end

  context "when user fails to log in with an optional first authentication key" do
    before do
      Datadog::AppSec::Monitor::Gateway::Watcher.watch_identity_events(gateway)

      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456")
    end

    let(:user_model) do
      stub_const("User", Class.new(ActiveRecord::Base)).tap do |klass|
        klass.establish_connection({adapter: "sqlite3", database: ":memory:"})
        klass.connection.create_table "users", force: :cascade do |t|
          t.string :username, null: false
          t.string :email, default: "", null: false
          t.string :encrypted_password, default: "", null: false
        end

        klass.class_eval do
          devise :database_authenticatable, :registerable, :validatable,
            authentication_keys: {email: false, username: true}
        end

        # prevent internal sql requests from showing up
        klass.count
      end
    end

    it "uses the attempted value of the required authentication key as the user login" do
      evaluated_data = []
      allow_any_instance_of(Datadog::AppSec::Context).to receive(:run_waf)
        .and_wrap_original do |original, data, *args|
          evaluated_data << data
          original.call(data, *args)
        end

      post("/users/sign_in", {user: {username: "JohnDoe", password: "wrong"}})

      expect(response).to be_unprocessable
      expect(http_service_entry_span.tags).to include("appsec.events.users.login.failure.usr.login" => "JohnDoe")
      expect(evaluated_data).to include(
        {"usr.login" => "JohnDoe", "server.business_logic.users.login.failure" => "invalid"},
      )
    end
  end

  context "when user fails to log in and the login cannot be extracted" do
    before do
      Datadog::AppSec::Monitor::Gateway::Watcher.watch_user_activity_events(gateway)

      allow(Datadog::AppSec.telemetry).to receive(:inc)
      allow_any_instance_of(Datadog::AppSec::Contrib::Devise::DataExtractor).to receive(:extract_login).and_return(nil)
      allow_any_instance_of(Datadog::AppSec::Contrib::Devise::DataExtractor)
        .to receive(:extract_login_from_params).and_return(nil)
    end

    it "reports the missing user login and ID" do
      post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}})

      expect(response).to be_unprocessable
      expect(Datadog::AppSec.telemetry).to have_received(:inc).with(
        "appsec", "instrum.user_auth.missing_user_login", 1, tags: {framework: "devise", event_type: "login_failure"},
      )
      expect(Datadog::AppSec.telemetry).to have_received(:inc).with(
        "appsec", "instrum.user_auth.missing_user_id", 1, tags: {framework: "devise", event_type: "login_failure"},
      )
    end
  end

  context "when user unsuccessfully logging because it is not permitted by custom logic" do
    before do
      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456", is_admin: false)

      post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}})
    end

    let(:user_model) do
      stub_const("User", Class.new(ActiveRecord::Base)).tap do |klass|
        klass.establish_connection({adapter: "sqlite3", database: ":memory:"})
        klass.connection.create_table "users", force: :cascade do |t|
          t.string :username, null: false
          t.string :email, default: "", null: false
          t.string :encrypted_password, default: "", null: false
          t.boolean :is_admin, default: false, null: false
        end

        klass.class_eval do
          devise :database_authenticatable, :registerable, :validatable

          def valid_for_authentication?
            super && is_admin?
          end
        end

        # prevent internal sql requests from showing up
        klass.count
      end
    end

    it "tracks login failure event" do
      expect(response).to be_unprocessable
      expect(response.body).to match(%r{<login-form>})

      expect(http_service_entry_trace.sampling_priority).to eq(Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP)

      expect(http_service_entry_span.tags).to include(
        "appsec.events.users.login.failure.track" => "true",
        "appsec.events.users.login.failure.usr.exists" => "true",
        "appsec.events.users.login.failure.usr.login" => "john.doe@example.com",
        "appsec.events.users.login.failure.usr.id" => "1",
        "_dd.appsec.usr.id" => "1",
        "_dd.appsec.usr.login" => "john.doe@example.com",
        "_dd.appsec.events.users.login.failure.auto.mode" => "identification",
      )
    end
  end

  context "when user unsuccessfully logging because it is not permitted and customer uses SDK to track successful login" do
    before do
      User.create!(username: "JohnDoe", email: "john.doe@example.com", password: "123456", is_admin: false)

      post("/users/sign_in", {user: {email: "john.doe@example.com", password: "123456"}})
    end

    let(:user_model) do
      stub_const("User", Class.new(ActiveRecord::Base)).tap do |klass|
        klass.establish_connection({adapter: "sqlite3", database: ":memory:"})
        klass.connection.create_table "users", force: :cascade do |t|
          t.string :username, null: false
          t.string :email, default: "", null: false
          t.string :encrypted_password, default: "", null: false
          t.boolean :is_admin, default: false, null: false
        end

        klass.class_eval do
          devise :database_authenticatable, :registerable, :validatable

          def valid_for_authentication?
            super && is_admin?
          end
        end

        # prevent internal sql requests from showing up
        klass.count
      end
    end

    let(:sessions_controller) do
      stub_const("TestSessionsController", Class.new(Devise::SessionsController)).class_eval do
        def new
          render plain: "<login-form>"
        end

        def create
          Datadog::Kit::AppSec::Events.track_login_failure(
            Datadog::Tracing.active_trace,
            Datadog::Tracing.active_span,
            user_exists: true,
            user_id: "42",
            "usr.login": "hello@gmail.com",
          )

          super
        end
      end
    end

    it "tracks login failure event with SDK overrides" do
      expect(response).to be_unprocessable
      expect(response.body).to match(%r{<login-form>})

      expect(http_service_entry_trace.sampling_priority).to eq(Datadog::Tracing::Sampling::Ext::Priority::USER_KEEP)

      expect(http_service_entry_span.tags).to include(
        "appsec.events.users.login.failure.track" => "true",
        "appsec.events.users.login.failure.usr.exists" => "true",
        "appsec.events.users.login.failure.usr.login" => "hello@gmail.com",
        "appsec.events.users.login.failure.usr.id" => "42",
        "_dd.appsec.usr.id" => "1",
        "_dd.appsec.usr.login" => "john.doe@example.com",
        "_dd.appsec.events.users.login.failure.sdk" => "true",
        "_dd.appsec.events.users.login.failure.auto.mode" => "identification",
      )
    end
  end
end
