#!/bin/sh
# Runs the dependency audit spec outside the bundle, with the bundler-audit
# gem that dependency_audit.sh installs. The spec skips all examples when
# bundler-audit is missing, so the script checks for the gem first.
# --options /dev/null keeps rspec from reading .rspec, which loads
# spec_helper and the bundle.
set -eu

if ! gem list --installed bundler-audit > /dev/null; then
  echo "bundler-audit is not installed. Run dependency_audit.sh first." >&2
  exit 1
fi

gem install --no-document rspec:3.13.2 # MANUAL-PIN: rspec
rspec --options /dev/null spec/tasks/dependency_audit_spec.rb
