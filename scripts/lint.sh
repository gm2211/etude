#!/bin/bash
# Runs every linter. CI (.github/workflows/lint.yml) and .githooks/pre-commit both go through here.
#   scripts/lint.sh [swift js python shell c ast]...   # no arguments: all of them
# Locally a tool that is not installed is skipped with a warning; with CI set it is a failure.
set -euo pipefail
cd "$(dirname "$0")/.."

failed=()

have() { # tool-name install-hint test-command...
  local name="$1" hint="$2"
  shift 2
  if "$@" >/dev/null 2>&1; then return 0; fi
  if [ -n "${CI:-}" ]; then
    echo "error: $name is not installed" >&2
    failed+=("$name (missing)")
  else
    echo "warning: skipping $name, not installed ($hint)" >&2
  fi
  return 1
}

run() { # label command...
  local label="$1"
  shift
  echo "==> $label"
  "$@" || failed+=("$label")
}

lint_swift() {
  have swiftlint "brew install swiftlint" command -v swiftlint || return 0
  run "swiftlint" swiftlint lint --strict --no-cache --quiet
}

lint_js() {
  have eslint "npm ci --ignore-scripts, under safe-run.sh --net" test -x node_modules/.bin/eslint || return 0
  run "eslint" node_modules/.bin/eslint --max-warnings 0 .
  run "eslint rule fixtures" node lint/test-eslint-rules.mjs
}

lint_python() {
  have ruff "uv tool install ruff" command -v ruff || return 0
  run "ruff" ruff check --no-cache .
}

lint_shell() {
  have shellcheck "brew install shellcheck" command -v shellcheck || return 0
  run "shellcheck" shellcheck mac/scripts/*.sh scripts/lint.sh .githooks/pre-commit
}

lint_c() {
  have cppcheck "brew install cppcheck" command -v cppcheck || return 0
  run "cppcheck" cppcheck --error-exitcode=1 --enable=warning,style,performance --inline-suppr --quiet \
    mac/Packages/KokoroTTS/Sources/CSherpaOnnx/shim.c
}

lint_ast() {
  have ast-grep "brew install ast-grep" command -v ast-grep || return 0
  run "ast-grep test" ast-grep test --skip-snapshot-tests
  run "ast-grep scan" ast-grep scan
}

[ $# -gt 0 ] || set -- swift js python shell c ast
for language in "$@"; do
  case "$language" in
    swift | js | python | shell | c | ast) "lint_$language" ;;
    *) echo "usage: scripts/lint.sh [swift js python shell c ast]..." >&2; exit 2 ;;
  esac
done

if [ ${#failed[@]} -gt 0 ]; then
  printf 'lint failed: %s\n' "${failed[@]}" >&2
  exit 1
fi
echo "lint: ok"
