#!/usr/bin/env bash
#
# Runs only the jvmTest classes plausibly affected by what you have changed.
#
#   ./test-changed.sh                 # working tree + everything since origin/main
#   ./test-changed.sh --staged-only   # index + working tree only, ignore the branch history
#   ./test-changed.sh --dry-run       # print the gradle command, run nothing
#   ./test-changed.sh --deep          # follow one extra hop through jvmMain callers
#   ./test-changed.sh --no-fallback   # report and exit 0 rather than running the full suite
#
# This is an INNER-LOOP tool. It selects tests by name and by whole-word symbol references, which
# is a heuristic — run the full `./gradlew :composeApp:check` before you commit. What it misses:
#
#   * Transitive reach. A test exercising ScheduleViewModel never names the Constants value it
#     depends on three layers down. `--deep` buys one hop through jvmMain callers and no more.
#   * The 64 *ScreenshotTest suites compose whole app previews, so ANY composable change can move
#     pixels in a suite that never mentions the composable. Touching composables/ or tabs/? Add
#     `--tests '*ScreenshotTest'` by hand.
#   * References made through strings or reflection: testTag literals, Ktor route paths,
#     localisation keys, JSON discriminators, Class.forName.
#   * Deletes and renames. A deleted file declares no symbols; a rename looks like an unrelated
#     add plus a delete.
#   * Non-Kotlin inputs (.spb fixtures, sentry.properties, the version catalog) are reported but
#     never mapped to a suite.
#
# Over-selection is harmless — it only costs time. Under-selection is the risk the list above is
# about, which is why "no test matched" falls back to the full suite rather than reporting green.
#
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"

# change MAIN_SRC and TEST_SRC to arrays to ensure they avoid possible spacing issues when used
# and to make both cleaner for updating with more paths in future
MAIN_SRC=(
  "composeApp/src/jvmMain/kotlin"
  "composeApp/src/commonMain/kotlin"
)
TEST_SRC=(
  "composeApp/src/jvmTest/kotlin"
)

# The other modules of this build, by directory — each maps to a `:<dir>:test` task. Read from
# settings.gradle.kts, so a new module is picked up the day it is included.
MODULE_DIRS="$(sed -nE 's/^include\(":([^"]+)"\)/\1/p' settings.gradle.kts | grep -v '^composeApp$' | paste -sd'|' -)"
MAX_PATTERNS=120          # past this a full run is cheaper than a vast --tests filter
BASE_REF="${BASE_REF:-origin/main}"

DRY_RUN=0
DEEP=0
FALLBACK=1
STAGED_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --dry-run)     DRY_RUN=1 ;;
    --deep)        DEEP=1 ;;
    --no-fallback) FALLBACK=0 ;;
    --staged-only) STAGED_ONLY=1 ;;
    -h|--help)     sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown flag: $arg" >&2; exit 2 ;;
  esac
done

# gradlew suite; When called with no arguments, it runs the full suite
# for every fallback below, Prints the command like a filtered run does
# and under --dry-run stops there -- a fallback used to exec straight past it.
# used by run_full_suite and at the very end of the script if there are arguments to pass
run_gradlew() {
  local cmd=( ./gradlew :composeApp:jvmTest -PfastTest "$@" )
  echo
  echo "${cmd[*]}"
  if (( DRY_RUN == 1 )); then
    exit 0
  fi
  exec "${cmd[@]}"
}

# The full suite; calls run_gradlew above
run_full_suite() {
  run_gradlew
}

# ── 1. What changed ──────────────────────────────────────────────────────────
changed_files() {
  # mb is only used in this function, so make it local
  local mb
  git --no-pager diff --name-only HEAD                       # unstaged + staged vs HEAD
  git --no-pager ls-files --others --exclude-standard        # brand-new untracked files
  # 1) use (( )) because STAGED_ONLY is an integer
  # 2) get rid of checking for [ -n "$mb" ]; can just use exit status of "$(git merge-base HEAD "$BASE_REF" 2>/dev/null)" call
  # 3) move mb="$(git merge...)" call up into the STAGED_ONLY/git rev if then block
  #    we can do this, because
  #     if [a] && [b]; then
  #       if [c]; then
  #         cmd
  #       fi
  #   is same as
  #     if [a] && [b] && [c]; then
  #         cmd
  #     fi
  if (( STAGED_ONLY == 0 )) && git rev-parse --verify --quiet "$BASE_REF" >/dev/null &&
        mb="$(git merge-base HEAD "$BASE_REF" 2>/dev/null)"; then
      git diff --name-only "$mb" HEAD
  fi
}

# make ALL_CHANGED into array; this allows the looping through files to be
# cleaner, since there will be no potential errors from files that might have spaces
ALL_CHANGED=()
mapfile -t ALL_CHANGED < <(changed_files | sort -u) || true
if (( ${#ALL_CHANGED[@]} == 0 )); then
  echo "nothing changed."
  exit 0
fi

# The app's own Kotlin only. Every other module of this build has its own suite that
# :composeApp:jvmTest cannot run, so a --tests pattern derived from one would match nothing. Those
# are reported at the end instead.
APP_KT='^composeApp/src/(jvmMain|commonMain|jvmTest|commonTest)/kotlin/.*\.kt$'

# Only files that still exist: a pattern derived from a deleted file matches nothing, and Gradle
# fails the whole invocation with "No tests found for given includes".

# make KT_CHANGED, NON_KT, and MODULES_CHANGED into arrays
KT_CHANGED=(); NON_KT=(); MODULES_CHANGED=()

# instead of using printf '%s\n' "$ALL_CHANGED" | grep to fine KT_CHANGED/NON_KT_MODULES_CHANGED
# loop through the files and use [[ $f =~ pattern ]] to find each
for f in "${ALL_CHANGED[@]}"; do
  # if file contains ${APP_KT} pattern, then it's KTC_CHANGED
  if [[ $f =~ ${APP_KT} ]]; then
    KT_CHANGED+=( "$f" )
  # if file does not contain ${APP_KT} and does not begin with one of the MODULE_DIRS then it's NON_KT
  elif ! [[ $f =~ ^($MODULE_DIRS)/ ]]; then
    NON_KT+=( "$f" )
  fi

  # if the file begins with one of the MODULE_DIRS then it's one of MODULES_CHANGED
  if [[ $f =~ ^($MODULE_DIRS)/ ]]; then
    # Which modules of this build a change touched. They are all modules of the root build now, so each
    # is a task on this wrapper — but :composeApp:jvmTest still does not run any of their suites.
    # "${f%%/*}" the first directory (maindir/subdir/file -> maindir) like sed -nE "s#^($MODULE_DIRS)/.*#\1#p" from original
    MODULES_CHANGED+=( "${f%%/*}" )
  fi
done

# now that MODULES_CHANGED is created by appending files, we need to sort them like before
mapfile -t MODULES_CHANGED < <(printf '%s\n' "${MODULES_CHANGED[@]}" | sort -u) || true

report_modules() {
  # check if MODULES_CHANGED is set by looking at the number of elements in the array
  if (( ${#MODULES_CHANGED[@]} == 0 )); then
    return 0
  fi
  echo
  echo "modules touched — :composeApp:jvmTest does not run their suites:"
  # loop through the changed modules as array
  for m in "${MODULES_CHANGED[@]}"; do
    echo "  ./gradlew :$m:test"
  done
}

# check that KT_CHANGED is 'unset' by checking if it contains 0 elements
# use (( )) for check because length is an integer
if (( ${#KT_CHANGED[@]} == 0 )); then
  echo "no app Kotlin changed (build files / resources / fixtures / other modules only):"
  # print NON_KT as array
  printf '%s\n' "${NON_KT[@]}" | sed 's/^/  /'
  report_modules
  # use (( )) since FALLBACK is an integer
  if (( FALLBACK == 0 )); then
    echo ">> --no-fallback: running nothing."
    exit 0
  fi
  echo ">> nothing to map from; running the full suite."
  run_full_suite
fi

# ── 2. Symbols to look for ───────────────────────────────────────────────────
# The file's own base name, every top-level type it declares, and every capitalised top-level
# function (i.e. every @Composable). Deliberately NOT lowercase functions or properties: `fun load`
# matches half the suite and the result stops being a filter.
symbols_of() {
  local f="$1"
  basename "$f" .kt
  grep -oE '^[[:space:]]*(public |internal |private |abstract |sealed |open |data |value |enum |annotation )*(class|object|interface)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*' "$f" 2>/dev/null | awk '{print $NF}'
  grep -oE '^[[:space:]]*(public |internal |private )?fun[[:space:]]+[A-Z][A-Za-z0-9_]*' "$f" 2>/dev/null | awk '{print $NF}'
  # A file with neither (a top-level `val`, a lowercase-only helper) would otherwise leave the
  # function's status at grep's 1, which `set -e` turns into a silent abort at the call site.
  return 0
}

# A jvmTest file becomes a --tests pattern only if it declares a class of its own name. Support
# files (MediaTabTestSupport.kt, AppPreviewSupport.kt, TestSingletons.kt) fail that check and fall
# through to the symbol search, which correctly fans out to every suite that uses them.
fqn_of_test_file() {
  local f="$1" cls pkg
  cls="$(basename "$f" .kt)"
  grep -qE "^[[:space:]]*(internal |public |abstract )?class[[:space:]]+${cls}\b" "$f" || return 1
  pkg="$(grep -m1 '^package ' "$f" | awk '{print $2}')"
  # use [[ ]] over [ ] for conditional
  if [[ -z $pkg ]]; then
    return 1
  fi
  echo "${pkg}.${cls}"
}

# make PATTERNS, SYMS, and UNMAPPED into arrays; this avoids the previous behavior
# where each variable had unneccesarynewlines inserted that then needed to be removed
# with sed '/^$/d'
PATTERNS=(); SYMS=(); UNMAPPED=()

for f in "${KT_CHANGED[@]}"; do
  # store file symbols in array
  FILE_SYMBOLS=()
  case "$f" in
    composeApp/src/jvmTest/*)
      if fqn=$(fqn_of_test_file "$f"); then
        # append fqn into PATTERNS array
        PATTERNS+=( "$fqn" )
      else
        # put file's symbols into an array and append them to SYMS
        mapfile -t FILE_SYMBOLS < <(symbols_of "$f") || true
        SYMS+=( "${FILE_SYMBOLS[@]}" )          # a changed test-support file
      fi
      ;;
    *)
      # put file's symbols into an array and append them to SYMS
      mapfile -t FILE_SYMBOLS < <(symbols_of "$f") || true
      SYMS+=( "${FILE_SYMBOLS[@]}" )
      # --deep: one extra hop. A change to a leaf util is usually exercised through its callers,
      # and those callers are what the tests actually name.
      # use (( )) for check since DEEP is an integer
      if (( DEEP == 1 )); then
        for s in "${FILE_SYMBOLS[@]}"; do
          #shellcheck disable=SC2013
          for caller in $(grep -rlw --include='*.kt' -- "$s" "${MAIN_SRC[@]}" 2>/dev/null); do
            # put file's caller symbols into an array and append them to SYMS
            CALLER_SYMBOLS=()
            mapfile -t CALLER_SYMBOLS < <(symbols_of "$caller") || true
            SYMS+=( "${CALLER_SYMBOLS[@]}" )
          done
        done
      fi
      ;;
  esac
done

# ── 3. Symbols → test classes ────────────────────────────────────────────────
mapfile -t SYMS < <(printf '%s\n' "${SYMS[@]}" | sort -u) || true
for s in "${SYMS[@]}"; do
  # make hits into array for cleaner appending/looping and no need for getting rid of newlines
  hits=()
  # (a) naming convention: Foo.kt -> Foo*Test.kt, FooBarTest.kt, ...
  # replace for t in $(find $TEST_SRC -name "${s}*Test*.kt" 2>/dev/null)...
  # because shellcheck recommends that looping over output of find is fragile
  # https://www.shellcheck.net/wiki/SC2044
  while IFS= read -r -d '' t; do
    hits+=( "$t" )
  done <   <(find "${TEST_SRC[@]}" -type f -name "${s}*Test*.kt" -print0)
  # (b) any test file mentioning the symbol as a whole word
  #shellcheck disable=SC2013
  for t in $(grep -rlw --include='*.kt' -- "$s" "${TEST_SRC[@]}" 2>/dev/null); do
    hits+=( "$t" )
  done
  found=0
  for t in "${hits[@]}"; do
    if fqn=$(fqn_of_test_file "$t"); then
      # append to PATTERNS as array
      PATTERNS+=( "$fqn" )
      found=1
    fi
  done
  # use (( )) for check because found is integer
  if (( found == 0 )); then
    # append into UNMAPPED as array when it's not found
    UNMAPPED+=( "$s" )
  fi
done

# sort PATTERNS array and get COUNT by using the array length
mapfile -t PATTERNS < <(printf '%s\n' "${PATTERNS[@]}" | sort -u) || true
COUNT=${#PATTERNS[@]}

# ── 4. Decide ────────────────────────────────────────────────────────────────
# use (( )) for check since COUNT is integer
if (( COUNT == 0 )); then
  echo "Kotlin changed but no test class references it:"
  printf '%s\n' "${KT_CHANGED[@]}" | sed 's/^/  /'
  echo "  unmatched symbols: ${UNMAPPED[*]}"
  # use (( )) for check since FALLBACK is integer
  if (( FALLBACK == 0 )); then
    echo ">> --no-fallback: running nothing."
    exit 0
  fi
  echo ">> That usually means the change is untested. Running the full suite so you find out."
  run_full_suite
fi

# use (( )) for comparison because COUNT and MAX_PATTERNS are both integers
if (( COUNT > MAX_PATTERNS )); then
  echo "$COUNT candidate suites — past the point where filtering pays. Running the full suite."
  run_full_suite
fi

# simplify ARGS generation, since it seems to just take the list of all patterns with spaces between
ARGS=()
# check if PATTERNS array is non-empty using (( )) since length is an integer
if (( ${#PATTERNS} > 0 )); then
  ARGS=( --tests "\"${PATTERNS[*]}\"" )
fi

echo "$COUNT suite(s) selected:"
printf '%s\n' "${PATTERNS[@]}" | sed 's/^/  /'
# check if NON_KT array is non-empty using (( )) since length is an integer
if (( ${#NON_KT[@]} > 0 )); then
  echo "note: non-Kotlin changes NOT covered by this selection:"
  printf '%s\n' "${NON_KT[@]}" | sed 's/^/  /'
fi
report_modules

# call the new run_gradlew function using the ARGS array
run_gradlew "${ARGS[@]}"
