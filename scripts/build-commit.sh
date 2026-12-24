#!/bin/zsh
# usage: xcodebuild ... EMBERPAD_COMMIT="$(scripts/build-commit.sh)" build
#
# Prints the commit of the checkout this script is in, for the EMBERPAD_COMMIT build setting (EP231), with -dirty after
# it when the checkout holds changes that are not committed. New files count: Xcode builds every .swift file in the
# synchronized folders, tracked or not. Prints nothing when this is not the top of a git checkout, as in a `git archive`
# copy, even one unpacked inside another repository; the app then says "commit not recorded".
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
ROOT=${0:A:h:h}
UP=$(git -C "$ROOT" rev-parse --show-cdup 2>/dev/null) && [[ -z $UP ]] || exit 0
COMMIT=$(git -C "$ROOT" rev-parse --verify HEAD 2>/dev/null) || exit 0
CHANGES=$(git -C "$ROOT" status --porcelain --untracked-files=normal 2>/dev/null) || exit 0
print -r -- "$COMMIT${CHANGES:+-dirty}"
