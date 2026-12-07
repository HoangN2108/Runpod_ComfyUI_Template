#!/usr/bin/env bash
# Add-on startup script for RunPod's official ComfyUI image (runpod/comfyui).
# The image already installs and starts ComfyUI at /workspace/runpod-slim/ComfyUI.
# This script runs in the background alongside it:
#   - downloads the models listed in your JSON into ComfyUI/models/<dir>
#   - copies a GitHub repo's files into ComfyUI/input
# then hands over to the image's own /start.sh (ComfyUI, JupyterLab, FileBrowser).
# Files already present are skipped, so restarts are fast.
#
# Environment variables (set them in the RunPod template):
#   MODELS_JSON_URL    URL of your models JSON (raw GitHub / Gist link)
#   HF_TOKEN           Hugging Face token (gated models)
#   CIVITAI_TOKEN      Civitai API key
#   INPUT_REPO_URL     GitHub repo copied into ComfyUI/input
#   INPUT_REPO_BRANCH  optional branch
#   GITHUB_TOKEN       only for a private INPUT_REPO_URL

set -uo pipefail

WORKSPACE="${WORKSPACE:-/workspace}"
COMFY_DIR="${COMFY_DIR:-$WORKSPACE/runpod-slim/ComfyUI}"
LOG="$WORKSPACE/provision.log"
MODELS_JSON_URL="${MODELS_JSON_URL:-}"
HF_TOKEN="${HF_TOKEN:-}"
CIVITAI_TOKEN="${CIVITAI_TOKEN:-}"
INPUT_REPO_URL="${INPUT_REPO_URL:-}"
INPUT_REPO_BRANCH="${INPUT_REPO_BRANCH:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"

log() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }

wait_for_comfy() {
    # On the very first start, the image copies ComfyUI into /workspace; wait for it.
    local i
    for i in $(seq 1 120); do
        [ -d "$COMFY_DIR/models" ] && return 0
        sleep 5
    done
    log "ComfyUI folder $COMFY_DIR not found after 10 minutes; creating it"
    mkdir -p "$COMFY_DIR/models" "$COMFY_DIR/input"
}

# Turn the JSON (several formats accepted) into lines: url<TAB>dir<TAB>filename
parse_models_json() {
    python3 - "$1" <<'PY'
import json, os, sys
from urllib.parse import urlparse, unquote

data = json.load(open(sys.argv[1], encoding="utf-8"))
out, seen = [], set()

def add(url, d, name=None):
    if not url or not d:
        return
    d = str(d).strip("/")
    if ".." in d.split("/"):
        print(f"skip unsafe dir: {d}", file=sys.stderr)
        return
    if not name:
        name = unquote(os.path.basename(urlparse(url).path)) or ""
    key = (d, name or url)
    if key in seen:
        return
    seen.add(key)
    out.append(f"{url}\t{d}\t{name}")

def from_obj(o, default_dir=None):
    if isinstance(o, str):
        add(o, default_dir)
    elif isinstance(o, dict):
        add(o.get("url"),
            o.get("dir") or o.get("directory") or o.get("folder") or default_dir,
            o.get("filename") or o.get("name"))

def walk_workflow(nodes):
    # ComfyUI workflow export: nodes[].properties.models = [{name,url,directory}]
    for n in nodes or []:
        for m in (n.get("properties") or {}).get("models") or []:
            from_obj(m)

if isinstance(data, list):                       # [ {...}, {...} ]
    for o in data:
        from_obj(o)
elif isinstance(data, dict):
    if "nodes" in data:                          # ComfyUI workflow JSON
        walk_workflow(data["nodes"])
        for sg in (data.get("definitions") or {}).get("subgraphs") or []:
            walk_workflow(sg.get("nodes"))
    if isinstance(data.get("models"), list):      # {"models": [ ... ]}
        for o in data["models"]:
            from_obj(o)
    for key, val in data.items():                # {"checkpoints": [url, ...], "loras": [...]}
        if key in ("models", "nodes", "links", "groups", "extra", "definitions", "config"):
            continue
        if isinstance(val, list):
            for o in val:
                from_obj(o, default_dir=key)

print("\n".join(out))
PY
}

download_one() {
    local url="$1" dir="$2" name="$3"
    local dest_dir="$COMFY_DIR/models/$dir"
    mkdir -p "$dest_dir"

    local -a headers=()
    case "$url" in
        *huggingface.co*) [ -n "$HF_TOKEN" ] && headers+=("Authorization: Bearer $HF_TOKEN") ;;
        *civitai.com*)    [ -n "$CIVITAI_TOKEN" ] && headers+=("Authorization: Bearer $CIVITAI_TOKEN") ;;
    esac

    if [ -z "$name" ] || [[ "$url" == *civitai.com/api/download* && "$name" =~ ^[0-9]+$ ]]; then
        # No usable filename: let the server name it (Civitai sends one)
        log "Downloading (server-named) -> models/$dir : $url"
        local -a hargs=()
        for h in "${headers[@]}"; do hargs+=(-H "$h"); done
        (cd "$dest_dir" && curl -fL -J -O --retry 3 "${hargs[@]}" "$url" >>"$LOG" 2>&1) \
            && log "  done" || log "  FAILED: $url"
        return
    fi

    local dest="$dest_dir/$name"
    if [ -s "$dest" ]; then
        log "Exists, skipping: models/$dir/$name"
        return
    fi

    log "Downloading -> models/$dir/$name"
    local ok=1
    if command -v aria2c >/dev/null 2>&1; then
        local -a aargs=()
        for h in "${headers[@]}"; do aargs+=(--header="$h"); done
        aria2c -q -x 8 -s 8 -k 1M --continue=true --allow-overwrite=true \
            "${aargs[@]}" -d "$dest_dir" -o "$name.part" "$url" >>"$LOG" 2>&1 && ok=0
    else
        local -a hargs=()
        for h in "${headers[@]}"; do hargs+=(-H "$h"); done
        curl -fL --retry 3 -C - "${hargs[@]}" -o "$dest.part" "$url" >>"$LOG" 2>&1 && ok=0
    fi

    if [ $ok -eq 0 ] && [ -s "$dest.part" ]; then
        mv "$dest.part" "$dest"
        log "  done ($(du -h "$dest" | cut -f1))"
    else
        log "  FAILED: $url  (check token / URL; partial file kept for resume)"
    fi
}

download_models() {
    local json="/tmp/models.json"
    if [ -n "$MODELS_JSON_URL" ]; then
        log "Fetching model list: $MODELS_JSON_URL"
        if ! curl -fsSL "$MODELS_JSON_URL" -o "$json"; then
            log "Could not fetch MODELS_JSON_URL, skipping model downloads"
            return
        fi
    elif [ -f "$WORKSPACE/models.json" ]; then
        cp "$WORKSPACE/models.json" "$json"
        log "Using $WORKSPACE/models.json"
    else
        log "No MODELS_JSON_URL and no $WORKSPACE/models.json, skipping model downloads"
        return
    fi

    local list
    if ! list="$(parse_models_json "$json" 2>>"$LOG")"; then
        log "Model JSON could not be parsed, see $LOG"
        return
    fi
    [ -z "$list" ] && { log "Model JSON had no downloadable entries"; return; }

    log "$(echo "$list" | wc -l) model(s) in list"
    while IFS=$'\t' read -r url dir name; do
        [ -n "$url" ] && download_one "$url" "$dir" "$name"
    done <<<"$list"
    log "Model downloads finished"
}

sync_input_repo() {
    [ -z "$INPUT_REPO_URL" ] && return
    local src="$WORKSPACE/input-repo"
    local dest="$COMFY_DIR/input"
    local url="${INPUT_REPO_URL%/}"
    [[ "$url" == *.git ]] || url="$url.git"
    local auth_url="$url"
    if [ -n "$GITHUB_TOKEN" ]; then
        auth_url="${url/https:\/\//https://x-access-token:${GITHUB_TOKEN}@}"
    fi

    if [ -d "$src/.git" ]; then
        log "Updating input files from $INPUT_REPO_URL..."
        git -C "$src" remote set-url origin "$auth_url"
        if ! git -C "$src" pull --ff-only >>"$LOG" 2>&1; then
            log "  pull failed, re-cloning"
            rm -rf "$src"
        fi
    fi
    if [ ! -d "$src/.git" ]; then
        log "Cloning input files from $INPUT_REPO_URL..."
        local -a bargs=()
        [ -n "$INPUT_REPO_BRANCH" ] && bargs=(--branch "$INPUT_REPO_BRANCH")
        if ! git clone --depth 1 "${bargs[@]}" "$auth_url" "$src" >>"$LOG" 2>&1; then
            log "  FAILED to clone input repo (check URL, or GITHUB_TOKEN for private repos)"
            return
        fi
    fi
    # Don't keep the token on disk
    git -C "$src" remote set-url origin "$url"

    mkdir -p "$dest"
    (cd "$src" && tar --exclude=.git -cf - .) | (cd "$dest" && tar -xf -)
    log "Input files copied to $dest ($(find "$src" -type f -not -path '*/.git/*' | wc -l) files)"
}

provision() {
    log "===== Provisioning started ====="
    if ! command -v aria2c >/dev/null 2>&1; then
        (apt-get update -qq && apt-get install -y -qq aria2) >>"$LOG" 2>&1 \
            || log "aria2 not installed, using curl"
    fi
    wait_for_comfy
    download_models
    sync_input_repo
    log "===== Done. In ComfyUI press R (or refresh the page) to see new models ====="
}

mkdir -p "$WORKSPACE"
provision &

# Hand over to the image's normal startup (ComfyUI on 8188, FileBrowser 8080, Jupyter 8888)
exec /start.sh
