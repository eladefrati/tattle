# Prints what make app records in the app about the source in the current directory: HEAD's
# short commit, with "-dirty" when the tree has changes, untracked files included. Outside a git
# checkout of its own, as in a source archive, it is the commit git wrote in
# scripts/archive-commit when it packed the archive (.gitattributes); changes made since are not
# seen. Prints an empty line when neither can be read, and never fails, so a build goes on
# without it. With --checkout, only a git checkout's commit is read.
#   sh scripts/source-commit.sh [--checkout]
top=$(git rev-parse --show-toplevel 2>/dev/null) || top=
if [ -z "$top" ] || [ "$(cd "$top" && pwd -P)" != "$(pwd -P)" ]; then
  commit=
  # Hex alone: the file as committed holds git's placeholder instead.
  [ "${1-}" = --checkout ] || commit=$(sed -n 's/^commit: \([0-9a-f]\{4,40\}\)$/\1/p' scripts/archive-commit 2>/dev/null)
  echo "$commit"
  exit 0
fi
commit=$(git rev-parse --short --verify --quiet HEAD) || commit=
if [ -n "$commit" ] && [ -n "$(git status --porcelain --untracked-files=normal 2>/dev/null)" ]; then
  commit=$commit-dirty
fi
echo "$commit"
