#!/bin/sh
# Work around the Xcode driver's dependency-file parsing when this working
# checkout's absolute path contains a literal colon. Other checkouts keep
# SwiftPM's default, and an explicit caller override wins.
set -eu

subcommand="$1"
shift
case "$(pwd -P)" in
  *:*)
    for arg in "$@"; do
      case "$arg" in
        --build-system|--build-system=*) exec swift "$subcommand" "$@" ;;
      esac
    done
    set -- --build-system native "$@"
    ;;
esac
exec swift "$subcommand" "$@"
