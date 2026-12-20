#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

STORAGE="local-lvm"
VG="pve"
NFS_MOUNT="/mnt/truenas_share"
BACKUP_DIR="${NFS_MOUNT}/proxmox-backups"
CONF_BAK_DIR="/root/lxc-conf-backups"
DEFAULT_JSON="${SCRIPT_DIR}/lxc-resize-plan.json"
TEMPLATE_DEFAULT="local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst"
BUFFER_GB=10

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

prompt_val() {
  local label="$1"
  local current="$2"
  local input
  read -r -p "  ${label} [${current}]: " input
  if [[ -n "$input" ]]; then
    printf '%s' "$input"
  else
    printf '%s' "$current"
  fi
}

configure_settings() {
  local force_prompt="${1:-0}"
  if (( force_prompt == 0 )); then
    echo ""
    echo "Current settings:"
    echo "  STORAGE          = $STORAGE"
    echo "  VG               = $VG"
    echo "  NFS_MOUNT        = $NFS_MOUNT"
    echo "  BACKUP_DIR       = $BACKUP_DIR"
    echo "  CONF_BAK_DIR     = $CONF_BAK_DIR"
    echo "  DEFAULT_JSON     = $DEFAULT_JSON"
    echo "  TEMPLATE_DEFAULT = $TEMPLATE_DEFAULT"
    echo "  BUFFER_GB        = $BUFFER_GB"
    read -r -p "Change any of these settings? [y/N]: " ans
    [[ "$ans" =~ ^[Yy]$ ]] || return 0
  fi

  local old_nfs="$NFS_MOUNT"
  STORAGE=$(prompt_val "STORAGE" "$STORAGE")
  VG=$(prompt_val "VG" "$VG")
  NFS_MOUNT=$(prompt_val "NFS_MOUNT" "$NFS_MOUNT")

  if [[ "$NFS_MOUNT" != "$old_nfs" ]]; then
    BACKUP_DIR="${NFS_MOUNT}/proxmox-backups"
  fi
  BACKUP_DIR=$(prompt_val "BACKUP_DIR" "$BACKUP_DIR")
  CONF_BAK_DIR=$(prompt_val "CONF_BAK_DIR" "$CONF_BAK_DIR")
  DEFAULT_JSON=$(prompt_val "DEFAULT_JSON" "$DEFAULT_JSON")
  TEMPLATE_DEFAULT=$(prompt_val "TEMPLATE_DEFAULT" "$TEMPLATE_DEFAULT")
  BUFFER_GB=$(prompt_val "BUFFER_GB" "$BUFFER_GB")
}

to_gb() {
  awk -v v="$1" 'BEGIN {
    num = v + 0
    if (v ~ /[Tt]$/) print num * 1024
    else if (v ~ /[Gg]$/) print num
    else if (v ~ /[Mm]$/) print num / 1024
    else if (v ~ /[Kk]$/) print num / (1024 * 1024)
    else print num / (1024 * 1024 * 1024)
  }'
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "[ERROR] Missing required command: $1"
    exit 1
  fi
}

preflight_apply() {
  require_cmd zstd
  require_cmd awk
  configure_settings 0

  if ! mountpoint -q "$NFS_MOUNT"; then
    echo "[ERROR] $NFS_MOUNT is not mounted. Aborting so backups cannot fill pve-root."
    return 1
  fi

  mkdir -p "$BACKUP_DIR" "$CONF_BAK_DIR"
}

# Extracts a single container object from a JSON file using awk (no Python/jq).
json_get_ct_block() {
  local json_file="$1" target_ctid="$2"
  awk -v target="$target_ctid" '
    BEGIN { in_ct=0; depth=0; found=0; buf="" }
    /"id"[[:space:]]*:[[:space:]]*/ {
      if (in_ct == 0) {
        # lookahead buffer not used; handle via line-based object capture below
      }
    }
    {
      line = $0
      if (in_ct == 0 && line ~ /^[[:space:]]*\{[[:space:]]*$/) {
        in_ct = 1; depth = 1; buf = line "\n"; next
      }
      if (in_ct == 1) {
        buf = buf line "\n"
        tmp = line
        opens = gsub(/\{/, "{", tmp)
        tmp = line
        closes = gsub(/\}/, "}", tmp)
        depth += opens - closes
        if (depth <= 0) {
          if (buf ~ ("\"id\"[[:space:]]*:[[:space:]]*" target "([[:space:]]*,|[[:space:]]*$)")) {
            printf "%s", buf
            found = 1
            exit 0
          }
          in_ct = 0; depth = 0; buf = ""
        }
      }
    }
    END { if (!found) exit 1 }
  ' "$json_file"
}

json_field_num_or_null() {
  local block="$1" key="$2"
  awk -v k="$key" '
    $0 ~ ("\"" k "\"[[:space:]]*:[[:space:]]*") {
      line = $0
      sub(/^[^:]*:[[:space:]]*/, "", line)
      sub(/,[[:space:]]*$/, "", line)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line == "null") print "null"; else print line + 0
      exit
    }
  ' <<< "$block"
}

json_field_str() {
  local block="$1" key="$2"
  awk -v k="$key" '
    $0 ~ ("\"" k "\"[[:space:]]*:[[:space:]]*") {
      line = $0
      sub(/^[^:]*:[[:space:]]*"/, "", line)
      sub(/"[[:space:]]*,?[[:space:]]*$/, "", line)
      gsub(/\\"/, "\"", line)
      print line
      exit
    }
  ' <<< "$block"
}

json_list_ctids_sorted() {
  local json_file="$1"
  awk '
    BEGIN { id=""; disk=-1 }
    /"id"[[:space:]]*:[[:space:]]*[0-9]+/ {
      line=$0; sub(/.*"id"[[:space:]]*:[[:space:]]*/, "", line); sub(/[^0-9].*/, "", line)
      id=line+0; disk=-1
    }
    /"actual_disk_gb"[[:space:]]*:[[:space:]]*[0-9]+/ {
      line=$0; sub(/.*"actual_disk_gb"[[:space:]]*:[[:space:]]*/, "", line); sub(/[^0-9].*/, "", line)
      disk=line+0
    }
    /^[[:space:]]*\}[[:space:]]*,?[[:space:]]*$/ {
      if (id != "") { printf "%d\t%d\n", disk, id; id=""; disk=-1 }
    }
  ' "$json_file" | sort -t$'\t' -k1,1nr -k2,2n | cut -f2
}

validate_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  [[ -f "$json_file" ]] || { echo "[ERROR] File not found: $json_file"; return 1; }

  grep -q '"containers"[[:space:]]*:[[:space:]]*\[' "$json_file" || {
    echo "[ERROR] Missing containers array in $json_file"
    return 1
  }

  local dupes
  dupes=$(awk '
    /"id"[[:space:]]*:[[:space:]]*[0-9]+/ {
      line=$0; sub(/.*"id"[[:space:]]*:[[:space:]]*/, "", line); sub(/[^0-9].*/, "", line)
      c[line]++
    }
    END { for (k in c) if (c[k] > 1) print k }
  ' "$json_file")
  if [[ -n "$dupes" ]]; then
    echo "[ERROR] Duplicate container IDs: $dupes"
    return 1
  fi

  local count
  count=$(grep -c '"id"[[:space:]]*:[[:space:]]*[0-9]' "$json_file" || true)
  echo "[OK] JSON structure check passed ($count container entries)."
}

build_interfaces_json() {
  local conf_clean="$1"
  local first=1
  local out="["

  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*(net[0-9]+)[[:space:]]*:[[:space:]]*(.+)$ ]] || continue
    local key="${BASH_REMATCH[1]}"
    local spec="${BASH_REMATCH[2]}"
    spec="${spec%"${spec##*[![:space:]]}"}"

    local name="" bridge="" hwaddr="" ip="" gw="" ip6="" gw6="" tag="" firewall="0" mode="none"
    IFS=',' read -ra parts <<< "$spec"
    local part k v
    for part in "${parts[@]}"; do
      part="${part#"${part%%[![:space:]]*}"}"
      part="${part%"${part##*[![:space:]]}"}"
      [[ "$part" == *=* ]] || continue
      k="${part%%=*}"
      v="${part#*=}"
      case "$k" in
        name) name="$v" ;;
        bridge) bridge="$v" ;;
        hwaddr) hwaddr="$v" ;;
        ip) ip="$v" ;;
        gw) gw="$v" ;;
        ip6) ip6="$v" ;;
        gw6) gw6="$v" ;;
        tag) tag="$v" ;;
        firewall) firewall="$v" ;;
      esac
    done

    if [[ "$ip" == "dhcp" ]]; then
      mode="dhcp"
    elif [[ -n "$ip" ]]; then
      mode="static"
    elif [[ "$ip6" == "dhcp" ]]; then
      mode="dhcp6"
    elif [[ -n "$ip6" ]]; then
      mode="static6"
    fi

    local tag_json="null"
    [[ "$tag" =~ ^[0-9]+$ ]] && tag_json="$tag"
    [[ "$firewall" =~ ^[0-9]+$ ]] || firewall="0"

    json_str_or_null() {
      if [[ -z "$1" ]]; then printf 'null'; else printf '"%s"' "$(json_escape "$1")"; fi
    }

    local obj
    obj=$(printf '{"key":"%s","name":%s,"bridge":%s,"hwaddr":%s,"mode":"%s","ip":%s,"gw":%s,"ip6":%s,"gw6":%s,"tag":%s,"firewall":%s,"raw":"%s"}' \
      "$(json_escape "$key")" \
      "$(json_str_or_null "$name")" \
      "$(json_str_or_null "$bridge")" \
      "$(json_str_or_null "$hwaddr")" \
      "$(json_escape "$mode")" \
      "$(json_str_or_null "$ip")" \
      "$(json_str_or_null "$gw")" \
      "$(json_str_or_null "$ip6")" \
      "$(json_str_or_null "$gw6")" \
      "$tag_json" \
      "$firewall" \
      "$(json_escape "$spec")")

    if (( first == 1 )); then
      out+="$obj"
      first=0
    else
      out+=",$obj"
    fi
  done < <(printf '%s\n' "$conf_clean" | awk '/^[[:space:]]*net[0-9]+[[:space:]]*:/ { print }' | sort -t: -k1,1V)

  out+="]"
  printf '%s' "$out"
}

export_json() {
  local out_file="${1:-$DEFAULT_JSON}"
  mkdir -p "$(dirname "$out_file")"

  local tmp_records tmp_out
  tmp_records=$(mktemp)
  tmp_out=$(mktemp "$(dirname "$out_file")/.lxc-plan.XXXXXX")

  echo "Scanning LXC containers -> $out_file ..."
  while read -r ctid status; do
    [[ -z "$ctid" ]] && continue

    local conf_raw conf hostname cores mem swap unpriv nameserver searchdomain
    conf_raw=$(pct config "$ctid" 2>/dev/null || true)
    [[ -n "$conf_raw" ]] || continue
    conf=$(printf '%s\n' "$conf_raw" | tr -d '\r')

    hostname=$(awk -F':[[:space:]]*' '/^hostname:/ {print $2; exit}' <<< "$conf")
    hostname="${hostname:-ct-${ctid}}"
    cores=$(awk '/^cores:/ {print $2; exit}' <<< "$conf"); cores="${cores:-1}"
    mem=$(awk '/^memory:/ {print $2; exit}' <<< "$conf"); mem="${mem:-512}"
    swap=$(awk '/^swap:/ {print $2; exit}' <<< "$conf"); swap="${swap:-0}"
    unpriv=$(awk '/^unprivileged:/ {print $2; exit}' <<< "$conf"); unpriv="${unpriv:-1}"
    nameserver=$(awk -F':[[:space:]]*' '/^nameserver:/ {print $2; exit}' <<< "$conf")
    searchdomain=$(awk -F':[[:space:]]*' '/^searchdomain:/ {print $2; exit}' <<< "$conf")

    local rootfs_entry vol_id vol_storage lv_name
    rootfs_entry=$(awk '/^rootfs:/ {print $2; exit}' <<< "$conf")
    vol_id="${rootfs_entry%%,*}"
    vol_storage="${vol_id%%:*}"
    lv_name="${vol_id#*:}"

    local disk_gb="null" disk_used_gb="null" rec_disk_gb="null" sort_disk="-1"
    if [[ -n "$vol_id" && "$vol_storage" == "$STORAGE" ]]; then
      local cur_lv
      cur_lv=$(lvs --noheadings --units g --nosuffix -o lv_size "${VG}/${lv_name}" 2>/dev/null | tr -d '[:space:]' || true)
      if [[ -n "$cur_lv" ]]; then
        disk_gb=$(awk -v x="$cur_lv" 'BEGIN { printf "%d", (x + 0.5) }')
        sort_disk="$disk_gb"
      fi

      if [[ "$status" == "running" ]]; then
        local used_raw
        used_raw=$(pct df "$ctid" 2>/dev/null | awk '$1=="rootfs" {print $4; exit}' || true)
        if [[ -n "$used_raw" ]]; then
          disk_used_gb=$(to_gb "$used_raw")
          rec_disk_gb=$(awk -v u="$disk_used_gb" -v b="$BUFFER_GB" 'BEGIN {
            c = int(u)
            if (u > c) c++
            t = c + b
            if (t < 2) t = 2
            printf "%d", t
          }')
          disk_used_gb=$(awk -v u="$disk_used_gb" 'BEGIN { printf "%.2f", u }')
        fi
      fi
    fi
    [[ "$rec_disk_gb" == "null" && "$disk_gb" != "null" ]] && rec_disk_gb="$disk_gb"

    local ns_json="null" sd_json="null"
    [[ -n "$nameserver" ]] && ns_json="\"$(json_escape "$nameserver")\""
    [[ -n "$searchdomain" ]] && sd_json="\"$(json_escape "$searchdomain")\""
    local ifaces_json
    ifaces_json=$(build_interfaces_json "$conf")

    cat <<EOF >> "$tmp_records"
${sort_disk}	${ctid}	    {
      "id": ${ctid},
      "name": "$(json_escape "$hostname")",
      "status": "$(json_escape "$status")",
      "unprivileged": ${unpriv},
      "storage": "$(json_escape "$vol_storage")",
      "lv_name": "$(json_escape "$lv_name")",
      "cpu": {
        "actual_cpu_cores": ${cores},
        "recommended_cpu_cores": ${cores}
      },
      "ram": {
        "actual_ram_mb": ${mem},
        "recommended_ram_mb": ${mem}
      },
      "swap": {
        "actual_swap_mb": ${swap},
        "recommended_swap_mb": ${swap}
      },
      "disk": {
        "actual_disk_gb": ${disk_gb},
        "actual_disk_used_gb": ${disk_used_gb},
        "recommended_disk_gb": ${rec_disk_gb}
      },
      "network": {
        "nameserver": ${ns_json},
        "searchdomain": ${sd_json},
        "interfaces": ${ifaces_json}
      }
    }
EOF
  done < <(pct list | awk 'NR>1 {print $1, $2}')

  {
    echo "{"
    echo "  \"version\": 2,"
    echo "  \"storage\": \"$(json_escape "$STORAGE")\","
    echo "  \"buffer_gb\": ${BUFFER_GB},"
    echo "  \"containers\": ["

    local total_lines first_ct=1
    mapfile -t sorted_rows < <(sort -t$'\t' -k1,1nr -k2,2n "$tmp_records")
    local row
    for row in "${sorted_rows[@]}"; do
      local body
      body=$(cut -f3- <<< "$row")
      if (( first_ct == 1 )); then
        first_ct=0
      else
        echo ","
      fi
      printf '%s' "$body"
    done
    echo ""
    echo "  ]"
    echo "}"
  } > "$tmp_out"

  mv "$tmp_out" "$out_file"
  rm -f "$tmp_records"
  echo "[OK] Exported JSON to: $out_file"
}

preview_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  validate_json "$json_file"

  echo ""
  echo "=== Diff Preview (Changes Only: $json_file) ==="
  local any=0
  while read -r ctid; do
    local blk name acpu rcpu aram rram aswap rswap adisk rdisk used_d
    blk=$(json_get_ct_block "$json_file" "$ctid") || continue
    name=$(json_field_str "$blk" "name")
    acpu=$(json_field_num_or_null "$blk" "actual_cpu_cores")
    rcpu=$(json_field_num_or_null "$blk" "recommended_cpu_cores")
    aram=$(json_field_num_or_null "$blk" "actual_ram_mb")
    rram=$(json_field_num_or_null "$blk" "recommended_ram_mb")
    aswap=$(json_field_num_or_null "$blk" "actual_swap_mb")
    rswap=$(json_field_num_or_null "$blk" "recommended_swap_mb")
    adisk=$(json_field_num_or_null "$blk" "actual_disk_gb")
    rdisk=$(json_field_num_or_null "$blk" "recommended_disk_gb")
    used_d=$(json_field_num_or_null "$blk" "actual_disk_used_gb")

    local diffs=""
    [[ "$acpu" != "$rcpu" ]] && diffs+="cpu ${acpu}->${rcpu}, "
    [[ "$aram" != "$rram" ]] && diffs+="ram ${aram}->${rram}MB, "
    [[ "$aswap" != "$rswap" ]] && diffs+="swap ${aswap}->${rswap}MB, "
    if [[ "$adisk" != "null" && "$rdisk" != "null" && "$adisk" != "$rdisk" ]]; then
      local act="SHRINK"
      (( rdisk > adisk )) && act="EXPAND"
      local ustr=""
      [[ "$used_d" != "null" ]] && ustr=" (used ${used_d}G)"
      diffs+="disk ${adisk}G->${rdisk}G [${act}]${ustr}, "
    fi
    diffs="${diffs%, }"
    if [[ -n "$diffs" ]]; then
      if (( any == 0 )); then
        printf "%-6s %-20s %s\n" "CTID" "NAME" "CHANGES"
        any=1
      fi
      printf "%-6s %-20s %s\n" "$ctid" "${name:0:20}" "$diffs"
    fi
  done < <(json_list_ctids_sorted "$json_file")

  (( any == 0 )) && echo "No changes detected."
}

set_ct_json_field() {
  local file="$1" ctid="$2" key="$3" new_val="$4"
  awk -v target="$ctid" -v key="$key" -v val="$new_val" '
    BEGIN { in_ct=0; depth=0; target_ct=0 }
    {
      line=$0
      if (in_ct == 0 && line ~ /^[[:space:]]*\{[[:space:]]*$/) {
        in_ct=1; depth=1; buf=line; next
      }
      if (in_ct == 1) {
        buf = buf "\n" line
        t=line; o=gsub(/\{/,"{",t); t=line; c=gsub(/\}/,"}",t)
        depth += o - c
        if (depth <= 0) {
          if (buf ~ ("\"id\"[[:space:]]*:[[:space:]]*" target "([[:space:]]*,|[[:space:]]*$)")) {
            n = split(buf, lines, "\n")
            for (i=1; i<=n; i++) {
              if (lines[i] ~ ("\"" key "\"[[:space:]]*:")) {
                has_comma = (lines[i] ~ /,[[:space:]]*$/) ? "," : ""
                sub(/:[[:space:]]*[^,[:space:]]+/, ": " val, lines[i])
                if (has_comma != "" && lines[i] !~ /,[[:space:]]*$/) lines[i] = lines[i] ","
              }
              print lines[i]
            }
          } else {
            print buf
          }
          in_ct=0; depth=0; buf=""
        }
        next
      }
      print line
    }
  ' "$file" > "${file}.tmp" && mv "${file}.tmp" "$file"
}

edit_json_table() {
  local json_file="${1:-$DEFAULT_JSON}"
  validate_json "$json_file"

  local work_json
  work_json=$(mktemp)
  cp "$json_file" "$work_json"

  while true; do
    echo ""
    echo "=== JSON Table Editor ($json_file) ==="
    printf "%-6s %-16s %-8s %-10s %-14s %-13s %-15s\n" \
      "CTID" "NAME" "STATUS" "CPU" "RAM(MB)" "SWAP(MB)" "DISK(GB/USED)"
    while read -r ctid; do
      local blk name status acpu rcpu aram rram aswap rswap adisk rdisk used_d
      blk=$(json_get_ct_block "$work_json" "$ctid") || continue
      name=$(json_field_str "$blk" "name")
      status=$(json_field_str "$blk" "status")
      acpu=$(json_field_num_or_null "$blk" "actual_cpu_cores")
      rcpu=$(json_field_num_or_null "$blk" "recommended_cpu_cores")
      aram=$(json_field_num_or_null "$blk" "actual_ram_mb")
      rram=$(json_field_num_or_null "$blk" "recommended_ram_mb")
      aswap=$(json_field_num_or_null "$blk" "actual_swap_mb")
      rswap=$(json_field_num_or_null "$blk" "recommended_swap_mb")
      adisk=$(json_field_num_or_null "$blk" "actual_disk_gb")
      rdisk=$(json_field_num_or_null "$blk" "recommended_disk_gb")
      used_d=$(json_field_num_or_null "$blk" "actual_disk_used_gb")
      printf "%-6s %-16s %-8s %-10s %-14s %-13s %s->%s (%sG)\n" \
        "$ctid" "${name:0:16}" "${status:0:8}" \
        "${acpu}->${rcpu}" "${aram}->${rram}" "${aswap}->${rswap}" \
        "$adisk" "$rdisk" "$used_d"
    done < <(json_list_ctids_sorted "$work_json")

    echo ""
    echo "Enter a CTID to edit, 's' to save, or 'q' to discard:"
    read -r -p "> " target
    case "$target" in
      q|Q) rm -f "$work_json"; echo "Discarded edits."; return 0 ;;
      s|S)
        mkdir -p "$(dirname "$json_file")"
        cp "$work_json" "$json_file"
        rm -f "$work_json"
        echo "[OK] Saved to $json_file"
        return 0
        ;;
      *)
        [[ "$target" =~ ^[0-9]+$ ]] || { echo "[WARN] Enter a numeric CTID, s, or q."; continue; }
        local blk
        blk=$(json_get_ct_block "$work_json" "$target") || { echo "[WARN] CT $target not found."; continue; }
        local rcpu rram rswap rdisk
        rcpu=$(json_field_num_or_null "$blk" "recommended_cpu_cores")
        rram=$(json_field_num_or_null "$blk" "recommended_ram_mb")
        rswap=$(json_field_num_or_null "$blk" "recommended_swap_mb")
        rdisk=$(json_field_num_or_null "$blk" "recommended_disk_gb")
        read -r -p "  recommended_cpu_cores [$rcpu]: " v; v="${v:-$rcpu}"; set_ct_json_field "$work_json" "$target" "recommended_cpu_cores" "$v"
        read -r -p "  recommended_ram_mb [$rram]: " v; v="${v:-$rram}"; set_ct_json_field "$work_json" "$target" "recommended_ram_mb" "$v"
        read -r -p "  recommended_swap_mb [$rswap]: " v; v="${v:-$rswap}"; set_ct_json_field "$work_json" "$target" "recommended_swap_mb" "$v"
        read -r -p "  recommended_disk_gb [$rdisk] (or null): " v; v="${v:-$rdisk}"; set_ct_json_field "$work_json" "$target" "recommended_disk_gb" "$v"
        ;;
    esac
  done
}

apply_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  preflight_apply
  preview_json "$json_file"

  echo ""
  read -r -p "Apply these changes now? [y/N]: " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || { echo "Aborted."; return 0; }

  while read -r ctid; do
    pct status "$ctid" >/dev/null 2>&1 || { echo "[SKIP] CT $ctid missing."; continue; }
    pct config "$ctid" 2>/dev/null | grep -q '^lock:' && { echo "[SKIP] CT $ctid locked."; continue; }

    local blk name acpu rcpu aram rram aswap rswap adisk rdisk
    blk=$(json_get_ct_block "$json_file" "$ctid") || continue
    name=$(json_field_str "$blk" "name")
    acpu=$(json_field_num_or_null "$blk" "actual_cpu_cores")
    rcpu=$(json_field_num_or_null "$blk" "recommended_cpu_cores")
    aram=$(json_field_num_or_null "$blk" "actual_ram_mb")
    rram=$(json_field_num_or_null "$blk" "recommended_ram_mb")
    aswap=$(json_field_num_or_null "$blk" "actual_swap_mb")
    rswap=$(json_field_num_or_null "$blk" "recommended_swap_mb")
    adisk=$(json_field_num_or_null "$blk" "actual_disk_gb")
    rdisk=$(json_field_num_or_null "$blk" "recommended_disk_gb")

    echo ""
    echo "--------------------------------------------------"
    echo "CT $ctid ($name)"
    cp "/etc/pve/lxc/${ctid}.conf" "${CONF_BAK_DIR}/${ctid}.conf.bak"

    if [[ "$acpu" != "$rcpu" || "$aram" != "$rram" || "$aswap" != "$rswap" ]]; then
      echo "  -> Setting cores=${rcpu}, memory=${rram}MB, swap=${rswap}MB..."
      pct set "$ctid" -cores "$rcpu" -memory "$rram" -swap "$rswap"
    fi

    if [[ "$adisk" != "null" && "$rdisk" != "null" && "$adisk" != "$rdisk" ]]; then
      if (( rdisk > adisk )); then
        echo "  -> Expanding rootfs online to ${rdisk}G..."
        pct resize "$ctid" rootfs "${rdisk}G"
      else
        if pct config "$ctid" | grep -qE '^mp[0-9]+:.*backup=1'; then
          echo "  -> [SKIP SHRINK] Mount point has backup=1 enabled."
          continue
        fi
        local was_running=0
        pct status "$ctid" | grep -q "running" && was_running=1
        echo "  -> Backing up CT $ctid to $BACKUP_DIR..."
        vzdump "$ctid" --mode stop --compress zstd --dumpdir "$BACKUP_DIR"
        local backup_file
        backup_file=$(ls -1t "${BACKUP_DIR}/vzdump-lxc-${ctid}-"*.tar.zst 2>/dev/null | head -n 1 || true)
        [[ -n "$backup_file" && -f "$backup_file" ]] || { echo "  -> [ERROR] Backup missing"; continue; }
        zstd -t "$backup_file"
        echo "  -> Restoring CT $ctid to ${rdisk}G on ${STORAGE}..."
        pct restore "$ctid" "$backup_file" --storage "$STORAGE" --rootfs "${STORAGE}:${rdisk}" --force
        pct set "$ctid" -cores "$rcpu" -memory "$rram" -swap "$rswap"
        (( was_running == 1 )) && pct start "$ctid"
      fi
    fi
  done < <(json_list_ctids_sorted "$json_file")

  echo ""
  echo "=== Final Thin Pool Status ==="
  lvs -a -o lv_name,vg_name,lv_size,data_percent,metadata_percent
}

restore_from_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  preflight_apply
  validate_json "$json_file"

  read -r -p "Enter CTID to restore (or blank to cancel): " ctid
  [[ -z "$ctid" ]] && { echo "Cancelled."; return 0; }
  [[ "$ctid" =~ ^[0-9]+$ ]] || { echo "[ERROR] Invalid CTID."; return 1; }

  local backup_file
  backup_file=$(ls -1t "${BACKUP_DIR}/vzdump-lxc-${ctid}-"*.tar.zst 2>/dev/null | head -n 1 || true)
  [[ -n "$backup_file" && -f "$backup_file" ]] || { echo "[ERROR] No backup found in $BACKUP_DIR"; return 1; }
  zstd -t "$backup_file"

  local blk rcpu rram rswap rdisk adisk orig_status
  blk=$(json_get_ct_block "$json_file" "$ctid") || { echo "[ERROR] CT $ctid not in JSON."; return 1; }
  orig_status=$(json_field_str "$blk" "status")
  rcpu=$(json_field_num_or_null "$blk" "recommended_cpu_cores")
  rram=$(json_field_num_or_null "$blk" "recommended_ram_mb")
  rswap=$(json_field_num_or_null "$blk" "recommended_swap_mb")
  rdisk=$(json_field_num_or_null "$blk" "recommended_disk_gb")
  adisk=$(json_field_num_or_null "$blk" "actual_disk_gb")
  [[ "$rdisk" == "null" ]] && rdisk="$adisk"

  [[ -f "/etc/pve/lxc/${ctid}.conf" ]] && cp "/etc/pve/lxc/${ctid}.conf" "${CONF_BAK_DIR}/${ctid}.conf.restore.bak"
  read -r -p "Overwrite/restore CT $ctid to ${STORAGE}:${rdisk}G now? [y/N]: " ok
  [[ "$ok" =~ ^[Yy]$ ]] || { echo "Aborted."; return 0; }

  pct restore "$ctid" "$backup_file" --storage "$STORAGE" --rootfs "${STORAGE}:${rdisk}" --cores "$rcpu" --memory "$rram" --swap "$rswap" --force
  [[ "$orig_status" == "running" ]] && pct start "$ctid"
  echo "[OK] Restore complete for CT $ctid."
}

create_from_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  require_cmd pct
  validate_json "$json_file"
  configure_settings 0

  read -r -p "Enter CTID to create from JSON backbone (or blank to cancel): " ctid
  [[ -z "$ctid" ]] && { echo "Cancelled."; return 0; }
  [[ "$ctid" =~ ^[0-9]+$ ]] || { echo "[ERROR] Invalid CTID."; return 1; }
  pct status "$ctid" >/dev/null 2>&1 && { echo "[ERROR] CT $ctid already exists."; return 1; }

  pveam list local 2>/dev/null || true
  read -r -p "Template volume ID [$TEMPLATE_DEFAULT]: " tmpl
  tmpl="${tmpl:-$TEMPLATE_DEFAULT}"

  local blk hostname unpriv rcpu rram rswap rdisk adisk
  blk=$(json_get_ct_block "$json_file" "$ctid") || { echo "[ERROR] CT $ctid not in JSON."; return 1; }
  hostname=$(json_field_str "$blk" "name")
  unpriv=$(json_field_num_or_null "$blk" "unprivileged")
  rcpu=$(json_field_num_or_null "$blk" "recommended_cpu_cores")
  rram=$(json_field_num_or_null "$blk" "recommended_ram_mb")
  rswap=$(json_field_num_or_null "$blk" "recommended_swap_mb")
  rdisk=$(json_field_num_or_null "$blk" "recommended_disk_gb")
  adisk=$(json_field_num_or_null "$blk" "actual_disk_gb")
  [[ "$rdisk" == "null" ]] && rdisk="${adisk:-8}"

  read -r -p "Create CT $ctid ($hostname) on ${STORAGE}:${rdisk}G now? [y/N]: " ok
  [[ "$ok" =~ ^[Yy]$ ]] || { echo "Aborted."; return 0; }

  pct create "$ctid" "$tmpl" --hostname "$hostname" --cores "$rcpu" --memory "$rram" --swap "$rswap" --storage "$STORAGE" --rootfs "${STORAGE}:${rdisk}" --unprivileged "$unpriv"
  echo "[OK] Created CT $ctid."
}

prompt_json_path() {
  local current_path="$1" prompt_label="$2" input_path
  read -r -p "$prompt_label [$current_path]: " input_path
  printf '%s' "${input_path:-$current_path}"
}

interactive_menu() {
  local json_file="$DEFAULT_JSON"
  while true; do
    echo ""
    echo "=== LXC Tuner Menu (Plan: $json_file) ==="
    echo "  1) Export LXC info to JSON"
    echo "  2) Validate JSON & preview diff"
    echo "  3) Apply changes from JSON"
    echo "  4) View & edit JSON table (save to file)"
    echo "  5) Restore LXC from JSON + backup"
    echo "  6) Create LXC backbone from JSON + template"
    echo "  7) Configure storage, paths & defaults"
    echo "  8) Exit"
    read -r -p "Choose an option [1-8]: " choice

    case "$choice" in
      1) configure_settings 0; json_file=$(prompt_json_path "$json_file" "Output JSON path"); export_json "$json_file" ;;
      2) json_file=$(prompt_json_path "$json_file" "JSON file to validate"); preview_json "$json_file" || true ;;
      3) json_file=$(prompt_json_path "$json_file" "JSON file to apply"); apply_json "$json_file" || true ;;
      4) json_file=$(prompt_json_path "$json_file" "JSON file to view/edit"); edit_json_table "$json_file" || true ;;
      5) json_file=$(prompt_json_path "$json_file" "JSON file to restore from"); restore_from_json "$json_file" || true ;;
      6) json_file=$(prompt_json_path "$json_file" "JSON file to create backbone from"); create_from_json "$json_file" || true ;;
      7) configure_settings 1; json_file="$DEFAULT_JSON" ;;
      8) exit 0 ;;
      *) echo "Invalid option." ;;
    esac
  done
}

interactive_menu