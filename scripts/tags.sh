# Image tag of each app: last commit that touched its folder, plus a
# timestamp if the folder has uncommitted changes.
# Sourced by deploy.sh and build-push.sh; tags already exported are kept.

tag_for() {
  local dir="poll-application/$1"
  local tag
  tag=$(git log -1 --format=%h -- "$dir")
  if [[ -n "$(git status --porcelain -- "$dir")" ]]; then
    tag="$tag-dirty-$(date +%s)"
  fi
  echo "$tag"
}

export POLL_TAG="${POLL_TAG:-$(tag_for poll)}"
export WORKER_TAG="${WORKER_TAG:-$(tag_for worker)}"
export RESULT_TAG="${RESULT_TAG:-$(tag_for result)}"
