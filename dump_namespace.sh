#!/usr/bin/env bash
#
# k8s-ns-export.sh - dump every namespaced resource of a namespace as clean,
# apply-ready YAML (one file per object).
#
# Missing prerequisites (curl, git, jq, kubectl, yq, krew, neat) are installed
# on demand, after an interactive yes/no confirmation (or --yes).

set -Eeuo pipefail
trap 'echo "ERROR: line $LINENO: $BASH_COMMAND" >&2' ERR

# ----------------------------------------------------------------------------
# Defaults / options
# ----------------------------------------------------------------------------
NS=""
CONTEXT=""
BASE="namespaces"
INCLUDE=""
EXCLUDE=""
NO_SECRETS=0
DRY_RUN=0
ASSUME_YES=0
VALIDATE=1

# Noisy / auto-generated resource types that are never useful to export.
DEFAULT_EXCLUDE="events,pods,replicasets,endpoints,endpointslices,controllerrevisions,leases,ingresses.extensions,bindings,podmetrics,ciliumendpoints,ciliumendpointslices,localsubjectaccessreviews,csistoragecapacities"

usage() {
  cat <<EOF
Usage: $0 <namespace> [options]

Options:
  -c, --context CTX      kubectl context to use (default: current)
  -o, --output-dir DIR   base output dir (default: namespaces -> DIR/<namespace>/)
  -i, --include a,b      only export these resource types (e.g. deployments,services)
  -x, --exclude a,b      additionally skip these resource types
      --no-secrets       skip Secrets
  -n, --dry-run          list what would be saved, write nothing
  -y, --yes              answer yes to all install/modify prompts
      --no-validate      skip the final 'kubectl apply --dry-run=server' check
  -h, --help             show this help
EOF
}

log()  { echo "$*"; }
warn() { echo "WARN: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    -c|--context)    CONTEXT=${2:?--context needs a value}; shift 2 ;;
    -o|--output-dir) BASE=${2:?--output-dir needs a value}; shift 2 ;;
    -i|--include)    INCLUDE=${2:?--include needs a value}; shift 2 ;;
    -x|--exclude)    EXCLUDE=${2:?--exclude needs a value}; shift 2 ;;
    --no-secrets)    NO_SECRETS=1; shift ;;
    -n|--dry-run)    DRY_RUN=1; shift ;;
    -y|--yes)        ASSUME_YES=1; shift ;;
    --no-validate)   VALIDATE=0; shift ;;
    -h|--help)       usage; exit 0 ;;
    -*)              die "Unknown option: $1" ;;
    *)               [ -z "$NS" ] || die "Unexpected argument: $1"; NS=$1; shift ;;
  esac
done
[ -n "$NS" ] || { usage; exit 1; }

TMP=""
STAGE=""
cleanup() {
  if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
  if [ -n "$TMP" ]; then rm -rf "$TMP"; fi
}
trap cleanup EXIT
TMP=$(mktemp -d)

# ----------------------------------------------------------------------------
# Platform detection
# ----------------------------------------------------------------------------
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in
  x86_64|amd64)   ARCH=amd64 ;;
  aarch64|arm64)  ARCH=arm64 ;;
  arm*)           ARCH=arm ;;
  *)              die "Unsupported architecture: $(uname -m)" ;;
esac

export PATH="${KREW_ROOT:-$HOME/.krew}/bin:$PATH"

# ----------------------------------------------------------------------------
# Interactive helpers
# ----------------------------------------------------------------------------
confirm() {  # confirm "question"  -> 0 = yes, 1 = no
  if [ "$ASSUME_YES" = 1 ]; then
    echo "$1 [y/N] y (--yes)"
    return 0
  fi
  if ! : </dev/tty 2>/dev/null; then
    die "$1 -- no terminal available to ask; rerun with --yes to allow"
  fi
  local ans
  read -r -p "$1 [y/N] " ans </dev/tty
  [[ "$ans" =~ ^[Yy]([Ee][Ss])?$ ]]
}

as_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    die "Root privileges needed for: $* (and sudo is not installed)"
  fi
}

pkg_install() {  # pkg_install <package>...
  if   command -v apt-get >/dev/null 2>&1; then as_root apt-get update -qq; as_root apt-get install -y "$@"
  elif command -v dnf     >/dev/null 2>&1; then as_root dnf install -y "$@"
  elif command -v yum     >/dev/null 2>&1; then as_root yum install -y "$@"
  elif command -v apk     >/dev/null 2>&1; then as_root apk add --no-cache "$@"
  elif command -v brew    >/dev/null 2>&1; then brew install "$@"
  else die "No supported package manager found. Install manually: $*"
  fi
}

ensure_pkg() {  # ensure_pkg <command> [<package>]
  if command -v "$1" >/dev/null 2>&1; then return 0; fi
  warn "'$1' not found"
  confirm "Install '${2:-$1}' with the system package manager?" || die "'$1' is required"
  pkg_install "${2:-$1}"
  hash -r
  command -v "$1" >/dev/null 2>&1 || die "'$1' still not found after install"
}

ensure_kubectl() {
  if command -v kubectl >/dev/null 2>&1; then return 0; fi
  warn "'kubectl' not found"
  confirm "Download the latest kubectl to /usr/local/bin/kubectl?" || die "'kubectl' is required"
  local v bin="$TMP/kubectl"
  v=$(curl -fsSL https://dl.k8s.io/release/stable.txt)
  curl -fsSL -o "$bin" "https://dl.k8s.io/release/${v}/bin/${OS}/${ARCH}/kubectl"
  as_root install -m 0755 "$bin" /usr/local/bin/kubectl
  hash -r
  command -v kubectl >/dev/null 2>&1 || die "kubectl install failed"
}

yq_ok() {  # we need mikefarah/yq v4, not the python 'yq' wrapper
  command -v yq >/dev/null 2>&1 && [[ "$(yq --version 2>&1)" == *mikefarah* ]]
}

ensure_yq() {
  if yq_ok; then return 0; fi
  warn "mikefarah/yq (v4) not found"
  confirm "Download yq to /usr/local/bin/yq?" || die "'yq' is required"
  local bin="$TMP/yq"
  curl -fsSL -o "$bin" "https://github.com/mikefarah/yq/releases/latest/download/yq_${OS}_${ARCH}"
  as_root install -m 0755 "$bin" /usr/local/bin/yq
  hash -r
  yq_ok || die "yq install failed (is another 'yq' earlier in PATH than /usr/local/bin?)"
}

persist_krew_path() {
  local rc
  case "${SHELL:-}" in */zsh) rc="$HOME/.zshrc" ;; *) rc="$HOME/.bashrc" ;; esac
  if grep -qs 'krew' "$rc"; then return 0; fi
  if confirm "Add ~/.krew/bin to PATH in $rc?"; then
    printf '\nexport PATH="${KREW_ROOT:-$HOME/.krew}/bin:$PATH"\n' >> "$rc"
    log "Updated $rc (open a new shell to pick it up)"
  fi
}

ensure_krew() {
  if command -v kubectl-krew >/dev/null 2>&1; then return 0; fi
  warn "'kubectl krew' not found"
  confirm "Install krew (kubectl plugin manager)?" || die "krew is required to install neat"
  (
    set -e
    cd "$TMP"
    krew="krew-${OS}_${ARCH}"
    curl -fsSLO "https://github.com/kubernetes-sigs/krew/releases/latest/download/${krew}.tar.gz"
    tar zxf "${krew}.tar.gz"
    "./${krew}" install krew
  )
  hash -r
  command -v kubectl-krew >/dev/null 2>&1 || die "krew install failed"
  persist_krew_path
}

ensure_neat() {
  if command -v kubectl-neat >/dev/null 2>&1; then return 0; fi
  warn "'kubectl neat' not found"
  confirm "Install kubectl-neat via krew?" || die "kubectl-neat is required"
  kubectl krew install neat
  hash -r
  command -v kubectl-neat >/dev/null 2>&1 || die "neat install failed"
}

ensure_pkg curl
ensure_pkg git
ensure_pkg jq
ensure_kubectl
ensure_yq
ensure_krew
ensure_neat

# ----------------------------------------------------------------------------
# kubectl setup
# ----------------------------------------------------------------------------
K=(kubectl)
if [ -n "$CONTEXT" ]; then K+=(--context "$CONTEXT"); fi

log "Context:   ${CONTEXT:-$(kubectl config current-context 2>/dev/null || echo '<none>')}"
log "Namespace: $NS"

"${K[@]}" get namespace "$NS" >/dev/null 2>"$TMP/err" \
  || die "Cannot get namespace '$NS': $(head -n1 "$TMP/err")"

# ----------------------------------------------------------------------------
# jq programs
# ----------------------------------------------------------------------------
# Selects exportable objects and emits "<name>\t<json>" lines.
JQ_SKIP=$(cat <<'EOF'
def skip:
  ((.metadata.ownerReferences // []) | length > 0)
  or (.kind == "Secret" and (
        (.type // "") == "kubernetes.io/service-account-token"
        or ((.type // "") | startswith("helm.sh/release"))
        or ((.metadata.annotations // {}) | has("cert-manager.io/certificate-name"))))
  or (.kind == "ConfigMap" and (.metadata.name | IN("kube-root-ca.crt", "openshift-service-ca.crt")));
.items[] | select(skip | not) | "\(.metadata.name)\t\(tojson)"
EOF
)

# Removes whatever is left after `kubectl neat` that blocks a clean re-apply.
JQ_CLEAN=$(cat <<'EOF'
def drop_annotations:
  if (.metadata.annotations // null) != null then
    .metadata.annotations |= with_entries(select(.key | test("^(kubectl\\.kubernetes\\.io/last-applied-configuration|deployment\\.kubernetes\\.io/revision|volume\\.kubernetes\\.io/|pv\\.kubernetes\\.io/|autoscaling\\.alpha\\.kubernetes\\.io/)") | not))
    | if (.metadata.annotations | length) == 0 then del(.metadata.annotations) else . end
  else . end;

del(.status,
    .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
    .metadata.generation, .metadata.selfLink, .metadata.managedFields,
    .metadata.deletionTimestamp, .metadata.deletionGracePeriodSeconds,
    .spec.template.metadata.creationTimestamp,
    .spec.jobTemplate.metadata.creationTimestamp,
    .spec.jobTemplate.spec.template.metadata.creationTimestamp)
| drop_annotations
| if .kind != "Namespace" then .metadata.namespace = $ns else . end
| if .kind == "Service" then
    del(.spec.clusterIP, .spec.clusterIPs, .spec.healthCheckNodePort)
  elif .kind == "PersistentVolumeClaim" then
    del(.spec.volumeName, .metadata.finalizers)
  elif .kind == "StatefulSet" then
    del(.spec.volumeClaimTemplates[]?.status, .spec.volumeClaimTemplates[]?.metadata.creationTimestamp)
  elif .kind == "Job" then
    del(.spec.selector,
        .metadata.labels["controller-uid"], .metadata.labels["batch.kubernetes.io/controller-uid"],
        .spec.template.metadata.labels["controller-uid"], .spec.template.metadata.labels["batch.kubernetes.io/controller-uid"])
  elif .kind == "Namespace" then
    del(.spec, .metadata.labels["kubernetes.io/metadata.name"])
  elif .kind == "ServiceAccount" then
    (if .secrets then
       .secrets |= map(select(.name | test("-token-") | not))
       | (if (.secrets | length) == 0 then del(.secrets) else . end)
     else . end)
  else . end
| if .metadata.labels == {} then del(.metadata.labels) else . end
| if .spec.template.metadata.labels == {} then del(.spec.template.metadata.labels) else . end
| if .spec.template.metadata == {} then del(.spec.template.metadata) else . end
EOF
)

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
in_list() {  # in_list <resource> <csv>  (matches "plural" or "plural.group")
  local r=$1 item
  local IFS=,
  for item in $2; do
    if [[ "$item" == "$r" || "$item" == "${r%%.*}" ]]; then return 0; fi
  done
  return 1
}

write_clean() {  # write_clean <json> <file> <secret:0|1>
  local obj=$1 file=$2 secret=$3
  (
    if [ "$secret" = 1 ]; then umask 077; fi
    mkdir -p "$(dirname "$file")"
    printf '%s' "$obj" \
      | kubectl neat -o json \
      | jq -S --arg ns "$NS" "$JQ_CLEAN" \
      | yq -P '.' > "$file"
  )
}

# ----------------------------------------------------------------------------
# Discover resource types
# ----------------------------------------------------------------------------
mapfile -t RESOURCES < <("${K[@]}" api-resources --verbs=list --namespaced=true -o name 2>/dev/null | sort -u)
[ "${#RESOURCES[@]}" -gt 0 ] || die "api-resources returned nothing (check cluster access)"

ALL_EXCLUDE="$DEFAULT_EXCLUDE"
if [ -n "$EXCLUDE" ]; then ALL_EXCLUDE="$ALL_EXCLUDE,$EXCLUDE"; fi
if [ "$NO_SECRETS" = 1 ]; then ALL_EXCLUDE="$ALL_EXCLUDE,secrets"; fi

DEST="$BASE/$NS"
if [ "$DRY_RUN" = 0 ]; then
  mkdir -p "$BASE"
  STAGE=$(mktemp -d "$BASE/.${NS}.XXXXXX")
fi

declare -A COUNT=()
declare -A DIR_OWNER=()
FAILED=()
SKIPPED=()

log ""
log "Exporting namespace '$NS' -> $DEST"

# ----------------------------------------------------------------------------
# Namespace object itself
# ----------------------------------------------------------------------------
if [ -z "$INCLUDE" ] || in_list namespaces "$INCLUDE"; then
  if ns_json=$("${K[@]}" get namespace "$NS" -o json 2>/dev/null); then
    if [ "$DRY_RUN" = 1 ]; then
      log "Would save: $DEST/namespace.yaml"
    elif write_clean "$ns_json" "$STAGE/namespace.yaml" 0; then
      log "Saved: $DEST/namespace.yaml"
      COUNT[namespaces]=1
    else
      FAILED+=("namespaces/$NS")
    fi
  fi
fi

# ----------------------------------------------------------------------------
# Namespaced resources
# ----------------------------------------------------------------------------
for r in "${RESOURCES[@]}"; do
  if [ -n "$INCLUDE" ] && ! in_list "$r" "$INCLUDE"; then continue; fi
  if in_list "$r" "$ALL_EXCLUDE"; then continue; fi

  if ! raw=$("${K[@]}" get "$r" -n "$NS" -o json 2>"$TMP/err"); then
    SKIPPED+=("$r: $(head -n1 "$TMP/err")")
    continue
  fi

  if ! items=$(jq -r "$JQ_SKIP" <<<"$raw" 2>"$TMP/err"); then
    FAILED+=("$r: jq: $(head -n1 "$TMP/err")")
    continue
  fi
  [ -n "$items" ] || continue

  # Folder = plural name; fall back to the full name on a collision between groups.
  dir=${r%%.*}
  if [[ -n "${DIR_OWNER[$dir]:-}" && "${DIR_OWNER[$dir]}" != "$r" ]]; then dir=$r; fi
  DIR_OWNER[$dir]=$r

  secret=0
  if [ "$r" = "secrets" ]; then secret=1; fi

  while IFS=$'\t' read -r name obj; do
    rel="$dir/${name//\//_}.yaml"
    if [ "$DRY_RUN" = 1 ]; then
      log "Would save: $DEST/$rel"
    elif write_clean "$obj" "$STAGE/$rel" "$secret"; then
      log "Saved: $DEST/$rel"
    else
      rm -f "$STAGE/$rel"
      FAILED+=("$r/$name")
      continue
    fi
    COUNT[$r]=$(( ${COUNT[$r]:-0} + 1 ))
  done <<<"$items"
done

# ----------------------------------------------------------------------------
# Finalize (atomic swap; never clobber a good dump with a partial one)
# ----------------------------------------------------------------------------
if [ "$DRY_RUN" = 0 ]; then
  if [ "${#FAILED[@]}" -gt 0 ]; then
    rm -rf "$DEST.partial"
    chmod 755 "$STAGE"
    mv "$STAGE" "$DEST.partial"
    STAGE=""
    warn "Some objects failed; previous dump left untouched. Partial output: $DEST.partial"
  else
    chmod 755 "$STAGE"
    if [ -d "$STAGE/secrets" ]; then chmod 700 "$STAGE/secrets"; fi
    rm -rf "$DEST"
    mv "$STAGE" "$DEST"
    STAGE=""
  fi
fi

# ----------------------------------------------------------------------------
# Validation
# ----------------------------------------------------------------------------
if [ "$DRY_RUN" = 0 ] && [ "$VALIDATE" = 1 ] && [ "${#FAILED[@]}" -eq 0 ]; then
  log ""
  log "Validating with server-side dry-run..."
  if "${K[@]}" apply --dry-run=server -f "$DEST" -R >"$TMP/validate.log" 2>&1; then
    log "Validation OK: all manifests are applyable."
  else
    warn "Validation reported problems:"
    grep -iE 'error|invalid|forbidden' "$TMP/validate.log" >&2 || cat "$TMP/validate.log" >&2
  fi
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
log ""
log "Summary"
total=0
if [ "${#COUNT[@]}" -gt 0 ]; then
  for r in "${!COUNT[@]}"; do
    printf '  %-55s %s\n' "$r" "${COUNT[$r]}"
  done | sort
  for r in "${!COUNT[@]}"; do total=$(( total + COUNT[$r] )); done
fi
log "  Total objects: $total"

if [ "${#SKIPPED[@]}" -gt 0 ]; then
  log ""
  warn "Skipped resource types (not listable / no access):"
  printf '  - %s\n' "${SKIPPED[@]}" >&2
fi

if [ "${#FAILED[@]}" -gt 0 ]; then
  log ""
  warn "Failed objects:"
  printf '  - %s\n' "${FAILED[@]}" >&2
  exit 1
fi

if [ "$DRY_RUN" = 0 ] && [ "$NO_SECRETS" = 0 ] && [ -d "$DEST/secrets" ]; then
  warn "$DEST/secrets contains base64-encoded secret data. Do not commit it unencrypted."
fi
