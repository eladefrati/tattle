# Prints what make app records in the app about the source in the current directory: HEAD's
# short commit, with "-dirty" when the tree has changes, untracked files included. Prints an
# empty line when it cannot be read, and never fails, so a build goes on without it. It is not
# read outside a git checkout of its own: a source archive, or one unpacked inside another
# repository, has none.
top=$(git rev-parse --show-toplevel 2>/dev/null) || top=
if [ -z "$top" ] || [ "$(cd "$top" && pwd -P)" != "$(pwd -P)" ]; then
  echo
  exit 0
fi
commit=$(git rev-parse --short --verify --quiet HEAD) || commit=
if [ -n "$commit" ] && [ -n "$(git status --porcelain --untracked-files=normal 2>/dev/null)" ]; then
  commit=$commit-dirty
fi
echo "$commit"
