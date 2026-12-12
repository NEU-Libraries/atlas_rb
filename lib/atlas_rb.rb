# frozen_string_literal: true

require "faraday"
require "faraday/multipart"
require "faraday/follow_redirects"
# Retry middleware. Faraday 2 extracted it into its own gem, so a stack
# without this require has no retry at all — see
# AtlasRb::FaradayHelper#retry_reads for the policy.
require "faraday/retry"
# Pooling adapter. Required here, not lazily, because the transport pins it on
# every connection — see AtlasRb::FaradayHelper#persistent_adapter.
require "faraday/net_http_persistent"
require "jwt"
require "openssl"
require "securerandom"
require_relative "atlas_rb/version"
require_relative "atlas_rb/errors"
require_relative "atlas_rb/configuration"
require_relative "atlas_rb/transport"
require_relative "atlas_rb/middleware/raise_on_read_error"
require_relative "atlas_rb/middleware/raise_on_stale_resource"
require_relative "atlas_rb/middleware/raise_on_resource_error"
require_relative "atlas_rb/middleware/raise_on_read_only_mode"
require_relative "atlas_rb/middleware/raise_on_backend_unavailable"
require_relative "atlas_rb/middleware/raise_on_tombstoned"
require_relative "atlas_rb/faraday_helper"
require_relative "atlas_rb/mash"
require_relative "atlas_rb/authentication"
require_relative "atlas_rb/resource"
require_relative "atlas_rb/community"
require_relative "atlas_rb/collection"
require_relative "atlas_rb/work"
require_relative "atlas_rb/file_set"
require_relative "atlas_rb/blob"
require_relative "atlas_rb/delegate"
require_relative "atlas_rb/compilation"
require_relative "atlas_rb/person"
# Every resolvable type has registered itself by now.
AtlasRb::Resource::TYPES.freeze
# Must follow every Resource subclass above: the typed writes delegate here.
require_relative "atlas_rb/resource_writes"
require_relative "atlas_rb/user"
require_relative "atlas_rb/admin"
require_relative "atlas_rb/admin/resource"
require_relative "atlas_rb/system"
require_relative "atlas_rb/system/user"
require_relative "atlas_rb/system/token"
require_relative "atlas_rb/system/work"
require_relative "atlas_rb/audit_event"
require_relative "atlas_rb/maintenance"
require_relative "atlas_rb/health"
require_relative "atlas_rb/metrics"

# Ruby client for the Atlas API — Northeastern University's institutional
# digital repository.
#
# ## Configuration
#
# Environment variables drive every request:
#
# - `ATLAS_URL`   — base URL of the Atlas API (e.g. `https://atlas.example.edu`).
# - `ATLAS_JWT`   — optional personal-access JWT (minted by Atlas's
#   `POST /nuid`). When set, the transport runs in bring-your-own-JWT mode:
#   the JWT is the bearer and no `User:` / `On-Behalf-Of:` headers are sent.
#   See {AtlasRb::FaradayHelper} for the mode semantics.
#
# The default (relay) path signs a short-lived ES256 assertion for the acting
# NUID with Cerberus's private key, configured via
# {AtlasRb.config#assertion_signing_key} / `assertion_signing_kid`. Identity is
# the signed `sub`; see {AtlasRb::FaradayHelper}.
#
# ## Resource hierarchy
#
#     {AtlasRb::Community}  →  {AtlasRb::Collection}  →  {AtlasRb::Work}
#                                                          ↓
#                                                       {AtlasRb::FileSet}
#                                                          ↓
#                                                       {AtlasRb::Blob}
#
# - **Community** — top-level org unit; may nest sub-Communities.
# - **Collection** — holds Works; lives directly under a Community.
# - **Work** — the bibliographic unit (article, thesis, dataset…); MODS
#   metadata is attached here.
# - **FileSet** — classified slot under a Work that owns one Blob.
# - **Blob** — the binary bytes themselves; supports streaming downloads
#   via {AtlasRb::Blob.content}.
#
# ## Quick start
#
# @example End-to-end: create a Work and attach a file
#   ENV["ATLAS_URL"] = "https://atlas.example.edu"
#   # plus a configured signing key (relay) or ENV["ATLAS_JWT"] (BYO-JWT)
#
#   community  = AtlasRb::Community.create(nil, "/tmp/community-mods.xml")
#   collection = AtlasRb::Collection.create(community["id"], "/tmp/coll-mods.xml")
#   work       = AtlasRb::Work.create(collection["id"], "/tmp/work-mods.xml")
#   blob       = AtlasRb::Blob.create(work["id"],
#                                     "/tmp/upload.tmp",
#                                     "thesis.pdf")
#
# @example Streaming a download
#   File.open("out.pdf", "wb") do |f|
#     AtlasRb::Blob.content(blob["id"]) { |chunk| f.write(chunk) }
#   end
module AtlasRb
  # The error hierarchy ({AtlasRb::Error}, {AtlasRb::StaleResourceError}) lives
  # in `atlas_rb/errors.rb`, required above.

  # The gem-wide configuration instance. Lazily initialized — host
  # applications register defaults via {AtlasRb.configure}.
  #
  # @return [AtlasRb::Configuration] the singleton configuration.
  def self.config
    @config ||= Configuration.new
  end

  # Yield the configuration for registration.
  #
  # When `default_nuid` or `default_on_behalf_of` are set, resource methods
  # that take `nuid:` / `on_behalf_of:` kwargs will fall through to the
  # registered callables whenever the caller omits the kwarg (or passes
  # `nil`). Caller-passed values always win.
  #
  # @yieldparam config [AtlasRb::Configuration] the configuration to mutate.
  # @return [AtlasRb::Configuration] the configured instance.
  #
  # @example Registering an ambient NUID source in a Rails initializer
  #   AtlasRb.configure do |config|
  #     config.default_nuid         = -> { Current.nuid }
  #     config.default_on_behalf_of = -> { Current.on_behalf_of }
  #   end
  def self.configure
    yield config
    config
  end

  # Test-environment helper that wipes Atlas state via `GET /reset`.
  #
  # **Do not call against production.** This exists so RSpec suites running
  # against a disposable Atlas instance can return to a clean baseline
  # between examples.
  class Reset
    extend AtlasRb::FaradayHelper

    # Reset the connected Atlas instance to a clean state.
    #
    # Atlas serves `GET /reset` with `require_auth` **skipped**. Development
    # and test need no credential. **Staging needs the system token**, which
    # Atlas compares directly, with no `User` lookup, and answers `404`
    # without it.
    #
    # So this call sends `Rails.application.credentials.atlas_system_token`
    # through {AtlasRb::FaradayHelper#system_connection} when the host has
    # one configured. Otherwise it uses **optional auth**: it signs an
    # assertion when a credential is available, and sends no `Authorization`
    # header otherwise, never raising {AtlasRb::ConfigurationError} for lack of
    # one. That lets a test `before(:suite)` reset before any acting nuid is set.
    #
    # @param nuid [String, nil] optional acting user's NUID. Used only on the
    #   optional-auth path, where a signing key signs it into the assertion
    #   `sub`; Atlas ignores it on this endpoint. Mostly here for symmetry.
    # @param on_behalf_of [String, nil] optional NUID. Falls through to
    #   {AtlasRb.config}.default_on_behalf_of when omitted.
    # @return [String] the raw response body from `GET /reset`, usually empty.
    # @raise [AtlasRb::ResourceError] on any non-2xx, `404` included. Atlas
    #   answers `404` where the reset is closed: in production, and in staging
    #   without the system token. A reset that did not happen has to be loud: a
    #   suite or task that carries on against un-wiped state fails somewhere
    #   else entirely.
    #
    # @example
    #   AtlasRb::Reset.clean
    def self.clean(nuid: nil, on_behalf_of: nil)
      conn = if system_token?
               system_connection({}, on_behalf_of: on_behalf_of)
             else
               connection({}, nuid, on_behalf_of: on_behalf_of, auth: :optional)
             end
      resp = conn.get("/reset")
      return resp.body if resp.success?

      raise AtlasRb::ResourceError.new("#{request_target(resp)} → #{resp.status}: the reset did not run",
                                       response: resp)
    end

    # A host without Rails, or without the credential, resets with optional
    # auth, as development and test allow.
    def self.system_token?
      defined?(Rails) && !Rails.application.credentials.atlas_system_token.to_s.empty?
    end
    private_class_method :system_token?
  end
end
