# Fork only: `lrgenius`, which runs the backend container only while Lightroom
# Classic needs it, from the fork's deploy worktree (see fork/README.md).
#
#   lrgenius          start the backend, open Lightroom Classic; stop and back up when it quits
#   lrgenius up       start the backend only
#   lrgenius down     stop the backend
#   lrgenius status   deploy commit, image, container state and /ping
#   lrgenius update   move the deploy worktree (plugin) to origin/deploy and pull its image
#   lrgenius token    print the access token (Plug-in Manager > Backend Server)
#   lrgenius logs     follow the backend log
#   lrgenius backup   stop the backend and copy the index volume to LRGENIUS_BACKUPS (keeps 5)
#
# Machine settings: ~/.config/lrgenius/env (zsh syntax, quoted values):
#   LRGENIUS_DEPLOY      the deploy worktree; Lightroom loads its plugin folder
#   LRGENIUS_INDEX_DIR   the plugin's custom DB location (an empty folder on the Mac)
#   LRGENIUS_ORIGINALS   folder holding the originals, mounted read-only
#   LRGENIUS_MODELS      model files (plain files, any filesystem)
#   LRGENIUS_BACKUPS     where `backup` writes .tgz files
#   LRGENIUS_REQUIRE     optional: a path that must exist before starting (an external drive)
#   LRGENIUS_IMAGE       optional: override the image (normally derived from the deploy commit)
#
# The image is ghcr.io/<owner>/lrgeniusai:sha-<deploy commit>-<arch>, the one
# fork-image.yml built from the very commit the plugin comes from, so plugin
# and backend always match.

lrgenius() {
  local envfile=~/.config/lrgenius/env
  [[ -r $envfile ]] || { print -u2 "lrgenius: $envfile is missing; see fork/README.md"; return 1; }
  local LRGENIUS_DEPLOY LRGENIUS_INDEX_DIR LRGENIUS_ORIGINALS LRGENIUS_MODELS \
        LRGENIUS_BACKUPS LRGENIUS_REQUIRE LRGENIUS_IMAGE LRGENIUS_PREVIEWS
  source "$envfile" || return 1
  local deploy=$LRGENIUS_DEPLOY
  [[ -d $deploy/fork ]] || { print -u2 "lrgenius: no deploy worktree at $deploy; see fork/README.md"; return 1; }
  local compose=$deploy/fork/compose.yml
  local url="http://127.0.0.1:19819"
  local app="Adobe Lightroom Classic"
  local arch; [[ $(uname -m) == arm64 ]] && arch=aarch64 || arch=x64
  local owner; owner=$(git -C "$deploy" remote get-url origin | sed -E 's#^(git@github.com:|https://github.com/)##; s#/.*##' | tr '[:upper:]' '[:lower:]')

  _lrgenius_image_for() { print "ghcr.io/$owner/lrgeniusai:sha-${1[1,7]}-$arch"; }

  # Lightroom renders view_photo JPEGs into the per-user temp folder; the compose
  # file mounts it. Resolved each time, created if macOS cleaned it away.
  local tmp; tmp="$(getconf DARWIN_USER_TEMP_DIR)"
  LRGENIUS_PREVIEWS="${tmp%/}/lrgenius-agent-previews"
  mkdir -p "$LRGENIUS_PREVIEWS"
  [[ -n $LRGENIUS_IMAGE ]] || LRGENIUS_IMAGE=$(_lrgenius_image_for "$(git -C "$deploy" rev-parse HEAD)")
  export LRGENIUS_IMAGE LRGENIUS_INDEX_DIR LRGENIUS_ORIGINALS LRGENIUS_MODELS LRGENIUS_PREVIEWS
  local dc=(docker compose -f "$compose")

  _lrgenius_mounted() {
    [[ -z $LRGENIUS_REQUIRE || -d $LRGENIUS_REQUIRE ]] && return 0
    print -u2 "lrgenius: $LRGENIUS_REQUIRE is not there (drive not mounted?)"; return 1
  }

  _lrgenius_up() {
    _lrgenius_mounted || return 1
    mkdir -p "$LRGENIUS_MODELS" || return 1
    "${dc[@]}" up -d || return 1
    local i
    for i in {1..30}; do
      curl -gsf "$url/ping" >/dev/null && { print "lrgenius: backend up at $url"; return 0; }
      sleep 1
    done
    print -u2 "lrgenius: backend did not answer /ping; see: lrgenius logs"; return 1
  }

  # Stop the backend (so the index is consistent) and tar the volume.
  _lrgenius_backup() {
    _lrgenius_mounted || { print -u2 "lrgenius: backup skipped"; return 1; }
    "${dc[@]}" stop >/dev/null 2>&1
    mkdir -p "$LRGENIUS_BACKUPS" || return 1
    local file="lrgenius-data-$(date +%Y%m%d-%H%M%S).tgz"
    docker run --rm --network none -v lrgenius-data:/data:ro -v "$LRGENIUS_BACKUPS:/backup" \
      --entrypoint tar "$LRGENIUS_IMAGE" czf "/backup/$file" -C /data . || return 1
    ls -1t "$LRGENIUS_BACKUPS"/lrgenius-data-*.tgz(N) | tail -n +6 | while read -r old; do rm -f -- "$old"; done
    print "lrgenius: index backed up to $LRGENIUS_BACKUPS/$file"
  }

  # Pull the image first, so a build that isn't published yet leaves the current
  # deploy (plugin and image) as it was.
  _lrgenius_update() {
    if pgrep -xq "$app"; then
      print -u2 "lrgenius: quit Lightroom Classic first (its plugin folder is about to change)"; return 1
    fi
    git -C "$deploy" fetch -q origin deploy || return 1
    local target; target=$(git -C "$deploy" rev-parse FETCH_HEAD)
    local current; current=$(git -C "$deploy" rev-parse HEAD)
    local image; image=$(_lrgenius_image_for "$target")
    docker pull -q "$image" >/dev/null || {
      print -u2 "lrgenius: $image is not published yet. Is its build done? gh run list -R $owner/LrGeniusAI -w fork-image.yml"
      return 1
    }
    if [[ $target == "$current" ]]; then
      print "lrgenius: already at ${target[1,7]}"
    else
      git -C "$deploy" checkout -q --detach "$target" || return 1
      print "lrgenius: deploy ${current[1,7]} -> ${target[1,7]}"
      git -C "$deploy" log --oneline --first-parent "$current..$target" | sed 's/^/  /'
    fi
    LRGENIUS_IMAGE=$image
    if docker ps -q --filter name='^geniusai-server$' | grep -q .; then _lrgenius_up; fi
    # Images of earlier deploys pile up otherwise; keep the current one and the backups' tar.
    docker images --format '{{.Repository}}:{{.Tag}}' "ghcr.io/$owner/lrgeniusai" |
      grep -vxF "$image" | xargs -r docker rmi -f >/dev/null 2>&1
    return 0
  }

  case "${1:-run}" in
    run)
      _lrgenius_up || return 1
      open -a "$app" || return 1
      # Wait for Lightroom to appear, then stop the backend once it quits.
      (
        local i
        for i in {1..120}; do pgrep -xq "$app" && break; sleep 1; done
        while pgrep -xq "$app"; do sleep 15; done
        _lrgenius_backup
      ) &>/dev/null &!
      print "lrgenius: backend will stop (and back up its index) when Lightroom Classic quits"
      ;;
    up)     _lrgenius_up ;;
    down)   "${dc[@]}" stop ;;
    update) _lrgenius_update ;;
    backup) _lrgenius_backup ;;
    status)
      print "deploy: $(git -C "$deploy" log -1 --format='%h %s (%cr)')"
      print "image:  $LRGENIUS_IMAGE"
      git -C "$deploy" fetch -q origin deploy 2>/dev/null &&
        [[ $(git -C "$deploy" rev-parse FETCH_HEAD) != $(git -C "$deploy" rev-parse HEAD) ]] &&
        print "        origin/deploy has moved on; run: lrgenius update"
      "${dc[@]}" ps; curl -gs "$url/ping" && print ;;
    token)  docker exec geniusai-server /app/geniusai-server token ;;
    logs)   "${dc[@]}" logs -f ;;
    *)      print -u2 "usage: lrgenius [run|up|down|status|update|token|logs|backup]"; return 2 ;;
  esac
}
