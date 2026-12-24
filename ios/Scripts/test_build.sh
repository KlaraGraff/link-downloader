# Sourced by the scripts that build the app. A local build is a test build: it gets its own name and bundle ID
# (see name_test_build.py) and "-test" in its file name. LD_RELEASE_BUILD=1 or a GitHub run makes a release build.
TEST_SUFFIX=-test
if [[ "${LD_RELEASE_BUILD:-}" == 1 || "${GITHUB_ACTIONS:-}" == true ]]; then TEST_SUFFIX=; fi

# Call this on the built app before it goes into the IPA.
mark_test_build() {
  [[ -z "$TEST_SUFFIX" ]] || python3 "$SCRIPT_DIR/name_test_build.py" "$1"
}

# A release never gets the name or bundle ID of a test build, for example from Local.xcconfig.
require_release_identity() {
  if [[ -z "$TEST_SUFFIX" && ( "$BUNDLE_ID" == *.test || "$DISPLAY_NAME" == *测试版* ) ]]; then
    echo "Error: this is the name or bundle ID of a test build: $DISPLAY_NAME, $BUNDLE_ID" >&2
    exit 1
  fi
}
