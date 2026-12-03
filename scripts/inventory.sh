#!/usr/bin/env bash
# Mesure ce que la sauvegarde de ce serveur contiendrait, et repère ce qui demande une attention.
#
# Principe de la sauvegarde : tout « / » est sauvegardé, sauf une courte liste d'exclusions
# (voir docs/technique/nouvelle-solution.md). Ce script ne choisit donc pas quoi garder : il mesure
# ce total, montre ce qui pèse, et signale ce qui échapperait à la sauvegarde ou à la restauration
# (autre disque monté, image Docker introuvable sur un registre, base à remplacer par un dump…).
#
# LECTURE SEULE : ne modifie, n'arrête et ne supprime rien. Les seules commandes lancées dans les
# conteneurs sont des requêtes SQL de lecture (taille des bases PostgreSQL), désactivables avec --no-db.
#
# Usage : sudo ./scripts/inventory.sh [--no-db] | tee inventaire.txt
set -Eeuo pipefail
IFS=$'\n\t'

# Exclusions fixes : systèmes de fichiers virtuels, temporaires, images Docker, caches, swap
readonly ROOT_EXCLUDES=(/proc /sys /dev /run /tmp /mnt /media /lost+found
                        /var/lib/docker /var/cache /var/tmp /swapfile /swap.img)
# Les volumes Docker sont sous /var/lib/docker mais contiennent des données : ils sont gardés
readonly DOCKER_VOLUMES=/var/lib/docker/volumes
# Caches d'outils, exclus où qu'ils soient
readonly EXCLUDE_PATTERNS=(.npm __pycache__ .mypy_cache .pytest_cache .ruff_cache icon_cache)
readonly GIT_SEARCH_ROOTS=(/opt /srv /var/www /home /root)
readonly DB_TIMEOUT=20

declare -a DB_EXCLUDES=()        # données brutes de bases, remplacées par un dump
declare -A DB_EXCLUDE_REASON=()
declare -a OTHER_DISK_PATHS=()   # données utiles situées sur un autre disque que « / »
declare -A OTHER_DISK_REASON=()
declare -a NOTES=()
DB_DUMP_BYTES=0
QUERY_DB=1
ROOT_DEVICE=""

#---
## Affiche l'aide
#---
usage() {
  cat <<'EOF'
Usage : sudo ./scripts/inventory.sh [--no-db] [--help]

Mesure le volume de la sauvegarde de ce serveur (tout « / » sauf les exclusions) et signale
ce qui demande une attention. Lecture seule.

  --no-db   ne pas interroger les bases PostgreSQL
  --help    affiche cette aide
EOF
}

#---
## Affiche un titre de section
## PARAMETERS : $1 : titre
#---
section() {
  printf '\n━━━ %s ━━━\n' "$1"
}

#---
## Convertit un nombre d'octets en taille lisible (Kio, Mio, Gio)
## PARAMETERS : $1 : octets
#---
human() {
  numfmt --to=iec-i --suffix=o --format='%.1f' "${1:-0}"
}

#---
## Joint des mots avec des espaces (IFS vaut retour à la ligne + tabulation dans ce script)
## PARAMETERS : $@ : mots
#---
join_words() {
  local IFS=' '
  echo "$*"
}

#---
## Masque d'éventuels identifiants dans une URL git (https://user:token@host → https://***@host)
## PARAMETERS : $1 : URL
#---
mask_url() {
  sed -E 's#(://)[^/@]+@#\1***@#' <<< "$1"
}

#---
## Arguments --exclude communs à toutes les mesures : exclusions fixes, caches, données brutes de bases
#---
exclude_args() {
  local path
  for path in "${ROOT_EXCLUDES[@]}" "${EXCLUDE_PATTERNS[@]}" "${DB_EXCLUDES[@]}"; do
    printf -- '--exclude=%s\n' "$path"
  done
}

#---
## Taille en octets d'un chemin, sur son seul système de fichiers, sans les exclusions (0 s'il n'existe pas)
## PARAMETERS : $1 : chemin, $2 : « raw » pour ne pas appliquer les exclusions (facultatif)
#---
size_of() {
  local path="$1" mode="${2:-}"
  [[ -e "$path" ]] || { echo 0; return; }
  local args=()
  [[ "$mode" == raw ]] || mapfile -t args < <(exclude_args)
  local out
  out=$(du -sxb "${args[@]}" -- "$path" 2>/dev/null || true)
  out="${out%%$'\t'*}"
  echo "${out:-0}"
}

#---
## Affiche une ligne « taille  chemin  commentaire »
## PARAMETERS : $1 : octets, $2 : chemin ou libellé, $3 : commentaire
#---
print_line() {
  printf '  %10s  %-45s %s\n' "$(human "$1")" "$2" "${3:-}"
}

#---
## Indique si un chemin est sur le même système de fichiers que « / »
## PARAMETERS : $1 : chemin
#---
is_on_root_fs() {
  [[ "$(stat -c %d -- "$1" 2>/dev/null)" == "$ROOT_DEVICE" ]]
}

#---
## Indique si un chemin est couvert par une exclusion fixe (hors volumes Docker, qui sont gardés)
## PARAMETERS : $1 : chemin
#---
is_excluded_path() {
  local path="$1" excluded
  [[ "$path" == "$DOCKER_VOLUMES"/* ]] && return 1
  for excluded in "${ROOT_EXCLUDES[@]}"; do
    [[ "$path" == "$excluded" || "$path" == "$excluded"/* ]] && return 0
  done
  return 1
}

#---
## Note une donnée utile située hors de « / » : elle devra être ajoutée explicitement à la sauvegarde
## PARAMETERS : $1 : chemin, $2 : raison
#---
add_other_disk_path() {
  local path="$1" reason="$2"
  if [[ -z "${OTHER_DISK_REASON[$path]+x}" ]]; then
    OTHER_DISK_PATHS+=("$path")
    OTHER_DISK_REASON[$path]="$reason"
  fi
}

#---
## Note un dossier de données brutes de base, exclu au profit d'un dump
## PARAMETERS : $1 : chemin, $2 : raison
#---
add_db_exclude() {
  local path="$1" reason="$2"
  if [[ -z "${DB_EXCLUDE_REASON[$path]+x}" ]]; then
    DB_EXCLUDES+=("$path")
    DB_EXCLUDE_REASON[$path]="$reason"
  fi
}

#---
## Machine, disques, et systèmes de fichiers montés hors de « / »
#---
inspect_system() {
  section "Machine"
  echo "  Nom        : $(hostname)"
  echo "  Système    : $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-inconnu}")"
  echo "  Date       : $(date '+%Y-%m-%d %H:%M')"
  echo
  df -h --output=target,fstype,size,used,avail,pcent -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null \
    | sed 's/^/  /' || true

  local target found=0
  while IFS= read -r target; do
    [[ "$target" == / || "$target" == /boot* ]] && continue
    is_excluded_path "$target" && continue
    if (( found == 0 )); then
      echo
      echo "  ⚠ Autres disques montés : la sauvegarde ne traverse pas les disques (--one-file-system)."
      echo "    Ceux qui contiennent des données doivent être ajoutés dans servers/<nom>.yaml :"
      found=1
    fi
    print_line "$(size_of "$target" raw)" "$target" "autre disque"
  done < <(df --output=target -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs 2>/dev/null | tail -n +2 || true)
}

#---
## Conteneurs Docker : bases (exclues au profit d'un dump), montages hors de « / », images à surveiller
#---
inspect_docker() {
  command -v docker >/dev/null || return 0
  section "Docker"

  local ids
  ids=$(docker ps -aq 2>/dev/null || true)
  if [[ -z "$ids" ]]; then
    echo "  Aucun conteneur."
    return 0
  fi

  local id name image status project digests
  local type source destination
  for id in $ids; do
    IFS=$'\t' read -r name image status project < <(docker inspect -f \
      '{{slice .Name 1}}{{"\t"}}{{.Config.Image}}{{"\t"}}{{.State.Status}}{{"\t"}}{{index .Config.Labels "com.docker.compose.project"}}' "$id")
    echo
    echo "  ● $name  ($image, $status${project:+, projet compose « $project »})"

    digests=$(docker image inspect -f '{{len .RepoDigests}}' "$image" 2>/dev/null || echo "?")
    if [[ "$digests" == 0 ]]; then
      echo "      ⚠ image construite localement, absente de tout registre"
      NOTES+=("Image $image ($name) : construite sur le serveur, donc non retéléchargeable. La pousser sur un registre ou vérifier que docker compose build la recrée")
    elif [[ "$image" != *:* || "$image" == *:latest ]]; then
      echo "      ⚠ version non épinglée (« latest ») : la restauration pourrait récupérer une autre version"
    fi

    local is_postgres=0 db_queried=0
    [[ "$image" == *postgres* || "$image" == *postgis* || "$image" == *timescale* ]] && is_postgres=1
    if (( is_postgres && QUERY_DB )) && [[ "$status" == running ]]; then
      inspect_postgres_container "$id" "$name" && db_queried=1
    fi
    if [[ "$image" == *vaultwarden* ]]; then
      NOTES+=("Vaultwarden ($name) : copie cohérente de db.sqlite3 par sqlite3 « .backup » avant chaque backup ; le reste du dossier data/ est sauvegardé tel quel")
    fi

    while IFS=$'\t' read -r type source destination; do
      [[ -n "$type" ]] || continue
      [[ "$type" == volume || "$type" == bind ]] || continue
      case "$source" in /var/run/docker.sock|/run/docker.sock|/etc/localtime|/etc/timezone) continue ;; esac

      if is_database_data_mount "$destination" "$image"; then
        add_db_exclude "$source" "données brutes de base ($name), remplacées par un dump"
        print_line "$(size_of "$source" raw)" "$source" "→ $destination  [EXCLU : dump à la place]"
        (( db_queried )) || NOTES+=("Base de $name : taille non mesurée ; le dump sera fait par dump-databases.sh")
      elif ! is_on_root_fs "$source"; then
        add_other_disk_path "$source" "montage de $name"
        print_line "$(size_of "$source" raw)" "$source" "→ $destination  [AUTRE DISQUE : à ajouter]"
      else
        print_line "$(size_of "$source")" "$source" "→ $destination  (inclus)"
      fi
    done < <(docker inspect -f '{{range .Mounts}}{{.Type}}{{"\t"}}{{.Source}}{{"\t"}}{{.Destination}}{{"\n"}}{{end}}' "$id")
  done

  echo
  docker system df 2>/dev/null | sed 's/^/  /' || true
  echo "  Images et conteneurs : exclus, retéléchargés à la restauration. Volumes : inclus."
}

#---
## Indique si un point de montage contient les fichiers bruts d'une base de données
## PARAMETERS : $1 : destination dans le conteneur, $2 : image
#---
is_database_data_mount() {
  local destination="$1" image="$2"
  case "$destination" in
    /var/lib/postgresql*|/var/lib/mysql*|/var/opt/mssql*|/data/db|/bitnami/postgresql*) return 0 ;;
  esac
  [[ "$image" == *mssql* && "$destination" == */data* ]]
}

#---
## Taille des bases d'un conteneur PostgreSQL (requête de lecture seule)
## PARAMETERS : $1 : id du conteneur, $2 : nom du conteneur
#---
inspect_postgres_container() {
  local id="$1" name="$2"
  local pg_user
  pg_user=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id" \
            | sed -n 's/^POSTGRES_USER=//p' | head -1)
  pg_user="${pg_user:-postgres}"

  local rows
  if ! rows=$(timeout "$DB_TIMEOUT" docker exec "$id" psql -U "$pg_user" -d postgres -Atc \
      "SELECT datname, pg_database_size(datname) FROM pg_database WHERE NOT datistemplate ORDER BY 2 DESC" 2>/dev/null); then
    echo "      ⚠ bases non interrogeables (utilisateur « $pg_user » ?)"
    return 1
  fi
  add_db_sizes "$rows"
}

#---
## Affiche et cumule les tailles de bases renvoyées par psql (lignes « nom|octets »)
## PARAMETERS : $1 : sortie de psql
#---
add_db_sizes() {
  local db bytes
  while IFS='|' read -r db bytes; do
    [[ -n "$db" ]] || continue
    printf '      base %-28s %10s\n' "$db" "$(human "$bytes")"
    DB_DUMP_BYTES=$(( DB_DUMP_BYTES + bytes ))
  done <<< "$1"
}

#---
## PostgreSQL installé directement sur la machine (hors Docker)
#---
inspect_postgres_host() {
  command -v psql >/dev/null || return 0
  systemctl is-active --quiet postgresql 2>/dev/null || return 0
  section "PostgreSQL (hors Docker)"

  add_db_exclude /var/lib/postgresql "données brutes PostgreSQL, remplacées par un dump"
  print_line "$(size_of /var/lib/postgresql raw)" /var/lib/postgresql "[EXCLU : dump à la place]"
  (( QUERY_DB )) || return 0
  local rows
  if rows=$(timeout "$DB_TIMEOUT" runuser -u postgres -- psql -Atc \
      "SELECT datname, pg_database_size(datname) FROM pg_database WHERE NOT datistemplate ORDER BY 2 DESC" 2>/dev/null); then
    add_db_sizes "$rows"
  fi
}

#---
## Ce qui pèse le plus dans la sauvegarde, pour repérer d'éventuels dossiers morts
#---
inspect_largest_dirs() {
  section "Ce qui pèse le plus dans la sauvegarde (exclusions déjà retirées)"
  local args=()
  mapfile -t args < <(exclude_args)
  local path
  for path in / /var /var/lib /usr /opt /srv /home /root; do
    [[ -d "$path" ]] || continue
    echo "  $path"
    du -xb -d1 "${args[@]}" -- "$path" 2>/dev/null | sort -rn | awk -v top="$path" '$2 != top' | head -6 \
      | while IFS=$'\t' read -r bytes sub; do
          printf '    %10s  %s\n' "$(human "$bytes")" "$sub"
        done || true
  done
  echo "  Ne retirer que des dossiers vraiment morts (anciens projets) : tout le reste sert à la restauration."
}

#---
## Logiciels installés hors du gestionnaire de paquets : sauvegardés (dans « / »), et à noter dans la photo d'état
#---
inspect_non_apt_software() {
  section "Logiciels installés hors apt (sauvegardés, à suivre dans la photo d'état)"
  if command -v dpkg-query >/dev/null; then
    echo "  Paquets apt                : $(dpkg-query -W -f='${Status}\n' 2>/dev/null | grep -c 'install ok installed' || true)"
  fi
  if command -v snap >/dev/null; then
    echo "  Paquets snap               : $(snap list 2>/dev/null | awk 'NR>1 {print $1}' | paste -sd ' ' - || true)"
  fi
  if command -v npm >/dev/null; then
    echo "  Modules npm globaux        : $(npm ls -g --depth=0 --parseable 2>/dev/null | tail -n +2 | xargs -r -n1 basename | paste -sd ' ' - || true)"
  fi
  if command -v pip3 >/dev/null; then
    echo "  Modules pip hors apt       : $(pip3 list --format=freeze 2>/dev/null | grep -cvE '^$' || true) (pip3 list)"
  fi
  echo "  Binaires dans /usr/local/bin : $(find /usr/local/bin -maxdepth 1 \( -type f -o -type l \) -printf '%f\n' 2>/dev/null | head -30 | paste -sd ' ' - || true)"
  echo "  Dossiers dans /opt         : $(find /opt -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | paste -sd ' ' - || true)"
}

#---
## Dépôts git : modifications non commitées et fichiers .env (tout est sauvegardé ; ceci est informatif)
#---
inspect_git_repos() {
  section "Dépôts git (sauvegardés en entier ; à surveiller)"
  local gitdir repo remote dirty env_files
  local found=0
  while IFS= read -r -d '' gitdir; do
    found=1
    repo=$(dirname "$gitdir")
    remote=$(git -c safe.directory='*' -C "$repo" remote get-url origin 2>/dev/null || echo "aucun remote")
    dirty=$(git -c safe.directory='*' -C "$repo" status --porcelain 2>/dev/null | grep -vc '^??' || true)
    env_files=$(find "$repo" -maxdepth 3 -name '.env*' -type f -not -path '*/node_modules/*' -printf '%P ' 2>/dev/null || true)
    echo "  ● $repo  ($(mask_url "$remote"))"
    [[ -n "$env_files" ]] && echo "      fichiers d'environnement : $env_files"
    if (( dirty > 0 )); then
      echo "      ⚠ $dirty fichier(s) modifié(s) non commité(s) : sauvegardés, mais à pousser sur git"
    fi
  done < <(find "${GIT_SEARCH_ROOTS[@]}" -xdev -maxdepth 5 -name .git -type d -prune -print0 2>/dev/null || true)
  (( found )) || echo "  Aucun dépôt trouvé."
}

#---
## Volume des exclusions fixes, pour information
#---
inspect_excluded() {
  section "Exclu de la sauvegarde"
  local path
  for path in /tmp /var/lib/docker /var/cache /var/tmp /swapfile /swap.img; do
    [[ -e "$path" ]] || continue
    if [[ "$path" == /var/lib/docker ]]; then
      print_line "$(size_of "$path" raw)" "$path" "images et conteneurs (volumes gardés à part)"
    else
      print_line "$(size_of "$path" raw)" "$path"
    fi
  done
  local find_args=() pattern
  for pattern in "${EXCLUDE_PATTERNS[@]}"; do find_args+=(-name "$pattern" -o); done
  unset 'find_args[-1]'
  local cache_bytes
  cache_bytes=$(find / -xdev -type d \( "${find_args[@]}" \) -prune -print0 2>/dev/null \
                | du -cb --files0-from=- 2>/dev/null | tail -1 | cut -f1 || true)
  print_line "${cache_bytes:-0}" "caches d'outils" "($(join_words "${EXCLUDE_PATTERNS[@]}"))"
  local db_path
  for db_path in "${DB_EXCLUDES[@]}"; do
    print_line "$(size_of "$db_path" raw)" "$db_path" "${DB_EXCLUDE_REASON[$db_path]}"
  done
  echo "  Également exclus : /proc /sys /dev /run /mnt /media (virtuels ou montages externes)."
}

#---
## Synthèse : volume total de la sauvegarde
#---
print_summary() {
  section "Synthèse"
  local root_bytes volumes_bytes=0 other_bytes=0 path
  root_bytes=$(size_of /)
  [[ -d "$DOCKER_VOLUMES" ]] && volumes_bytes=$(size_of "$DOCKER_VOLUMES")
  for path in "${OTHER_DISK_PATHS[@]}"; do
    other_bytes=$(( other_bytes + $(size_of "$path") ))
  done
  local total=$(( root_bytes + volumes_bytes + other_bytes + DB_DUMP_BYTES ))

  printf '  Système de fichiers « / » (hors exclusions)  : %10s\n' "$(human "$root_bytes")"
  printf '  Volumes Docker                               : %10s\n' "$(human "$volumes_bytes")"
  printf '  Données sur d'"'"'autres disques (à ajouter)     : %10s\n' "$(human "$other_bytes")"
  printf '  Dumps de bases (estimation haute)            : %10s\n' "$(human "$DB_DUMP_BYTES")"
  printf '  TOTAL brut                                   : %10s\n' "$(human "$total")"
  printf '  Estimation compressée (restic, ÷2 à ÷3)      : %10s à %s\n' "$(human $(( total / 3 )))" "$(human $(( total / 2 )))"
  echo "  Chaque backup suivant n'ajoute que ce qui a changé. Offre gratuite Backblaze B2 : 10 Go pour tous les serveurs."

  if (( ${#OTHER_DISK_PATHS[@]} > 0 )); then
    echo
    echo "  À ajouter explicitement dans servers/<nom>.yaml (autre disque) :"
    for path in "${OTHER_DISK_PATHS[@]}"; do echo "    + $path  (${OTHER_DISK_REASON[$path]})"; done
  fi
  if (( ${#NOTES[@]} > 0 )); then
    section "Points d'attention"
    local note
    for note in "${NOTES[@]}"; do echo "  • $note"; done
  fi
}

main() {
  while (( $# > 0 )); do
    case "$1" in
      --no-db) QUERY_DB=0 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Option inconnue : $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
  done
  if (( EUID != 0 )); then
    echo "À lancer en root (sudo), sinon les tailles sont incomplètes." >&2
    exit 1
  fi
  ROOT_DEVICE=$(stat -c %d /)

  inspect_system
  inspect_docker
  inspect_postgres_host
  inspect_largest_dirs
  inspect_non_apt_software
  inspect_git_repos
  inspect_excluded
  print_summary
}

main "$@"
