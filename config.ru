# ABOUTME: Rack entry point -- boots api.rb and serves the Roda application.
# ABOUTME: Used by `puma` in the container and by `bundle exec puma` on the host.

# frozen_string_literal: true

require_relative 'api'

run API.freeze.app
