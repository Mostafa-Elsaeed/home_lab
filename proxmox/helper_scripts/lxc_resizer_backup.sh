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

prompt_val() {
  local label="$1"
  local current="$2"
  local input
  read -r -p "  ${label} [${current}]: " input
  if [[ -n "$input" ]]; then
    echo "$input"
  else
    echo "$current"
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
  require_cmd python3
  configure_settings 0

  if ! mountpoint -q "$NFS_MOUNT"; then
    echo "[ERROR] $NFS_MOUNT is not mounted. Aborting so backups cannot fill pve-root."
    return 1
  fi

  mkdir -p "$BACKUP_DIR" "$CONF_BAK_DIR"
}

export_json() {
  require_cmd python3
  local out_file="${1:-$DEFAULT_JSON}"
  mkdir -p "$(dirname "$out_file")"

  local tmp_jsonl
  tmp_jsonl=$(mktemp)

  echo "Scanning LXC containers -> $out_file ..."
  while read -r ctid status; do
    [[ -z "$ctid" ]] && continue

    local conf hostname cores mem swap rootfs_entry vol_id vol_storage lv_name
    conf=$(pct config "$ctid" 2>/dev/null || true)
    [[ -z "$conf" ]] && continue

    hostname=$(awk -F': ' '/^hostname:/ {print $2; exit}' <<< "$conf")
    hostname="${hostname:-ct-${ctid}}"
    cores=$(awk '/^cores:/ {print $2; exit}' <<< "$conf")
    cores="${cores:-1}"
    mem=$(awk '/^memory:/ {print $2; exit}' <<< "$conf")
    mem="${mem:-512}"
    swap=$(awk '/^swap:/ {print $2; exit}' <<< "$conf")
    swap="${swap:-0}"

    rootfs_entry=$(awk '/^rootfs:/ {print $2; exit}' <<< "$conf")
    vol_id="${rootfs_entry%%,*}"
    vol_storage="${vol_id%%:*}"
    lv_name="${vol_id#*:}"

    local disk_gb="null" disk_used_gb="null" rec_disk_gb="null"

    if [[ -n "$vol_id" && "$vol_storage" == "$STORAGE" ]]; then
      local cur_lv
      cur_lv=$(lvs --noheadings --units g --nosuffix -o lv_size "${VG}/${lv_name}" 2>/dev/null | tr -d '[:space:]' || true)
      if [[ -n "$cur_lv" ]]; then
        disk_gb=$(awk -v x="$cur_lv" 'BEGIN { printf "%d", (x + 0.5) }')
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

    if [[ "$rec_disk_gb" == "null" && "$disk_gb" != "null" ]]; then
      rec_disk_gb="$disk_gb"
    fi

    printf '%s\n' "$conf" | python3 - "$tmp_jsonl" "$ctid" "$hostname" "$status" "$vol_storage" "$lv_name" \
      "$cores" "$mem" "$swap" "$disk_gb" "$disk_used_gb" "$rec_disk_gb" <<'PY'
import json, re, sys

(out_path, ctid, name, status, storage, lv_name,
 cores, mem, swap, disk_gb, disk_used_gb, rec_disk_gb) = sys.argv[1:]

conf_text = sys.stdin.read().replace("\r\n", "\n").replace("\r", "\n")

nameserver = None
searchdomain = None
unprivileged = 1
interfaces = []

net_re = re.compile(r"^\s*(net\d+)\s*:\s*(.+)$")

for line in conf_text.splitlines():
    stripped = line.strip()
    if not stripped:
        continue

    if stripped.startswith("nameserver:"):
        val = stripped.split(":", 1)[1].strip()
        nameserver = val or None
    elif stripped.startswith("searchdomain:"):
        val = stripped.split(":", 1)[1].strip()
        searchdomain = val or None
    elif stripped.startswith("unprivileged:"):
        val = stripped.split(":", 1)[1].strip()
        if val.isdigit():
            unprivileged = int(val)
    else:
        m = net_re.match(line)
        if m:
            key, spec = m.group(1), m.group(2).strip()
            parts = {}
            for item in spec.split(","):
                item = item.strip()
                if "=" in item:
                    k, v = item.split("=", 1)
                    parts[k.strip()] = v.strip()

            ip_val = parts.get("ip")
            ip6_val = parts.get("ip6")
            if ip_val == "dhcp":
                mode = "dhcp"
            elif ip_val:
                mode = "static"
            elif ip6_val == "dhcp":
                mode = "dhcp6"
            elif ip6_val:
                mode = "static6"
            else:
                mode = "none"

            tag_val = int(parts["tag"]) if parts.get("tag", "").isdigit() else None
            fw_val = int(parts["firewall"]) if parts.get("firewall", "").isdigit() else 0

            interfaces.append({
                "key": key,
                "name": parts.get("name"),
                "bridge": parts.get("bridge"),
                "hwaddr": parts.get("hwaddr"),
                "mode": mode,
                "ip": ip_val,
                "gw": parts.get("gw"),
                "ip6": ip6_val,
                "gw6": parts.get("gw6"),
                "tag": tag_val,
                "firewall": fw_val,
                "raw": spec,
            })

interfaces.sort(key=lambda x: int(re.sub(r"\D", "", x["key"]) or 0))

record = {
    "id": int(ctid),
    "name": name,
    "status": status,
    "unprivileged": unprivileged,
    "storage": storage,
    "lv_name": lv_name,
    "cpu": {
        "actual_cpu_cores": int(cores),
        "recommended_cpu_cores": int(cores),
    },
    "ram": {
        "actual_ram_mb": int(mem),
        "recommended_ram_mb": int(mem),
    },
    "swap": {
        "actual_swap_mb": int(swap),
        "recommended_swap_mb": int(swap),
    },
    "disk": {
        "actual_disk_gb": None if disk_gb == "null" else int(disk_gb),
        "actual_disk_used_gb": None if disk_used_gb == "null" else float(disk_used_gb),
        "recommended_disk_gb": None if rec_disk_gb == "null" else int(rec_disk_gb),
    },
    "network": {
        "nameserver": nameserver,
        "searchdomain": searchdomain,
        "interfaces": interfaces,
    },
}

with open(out_path, "a", encoding="utf-8") as f:
    f.write(json.dumps(record) + "\n")
PY
  done < <(pct list | awk 'NR>1 {print $1, $2}')

  python3 - "$tmp_jsonl" "$out_file" "$STORAGE" "$BUFFER_GB" <<'PY'
import json, os, sys, tempfile

src, dst, storage, buffer_gb = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
containers = []
with open(src, encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if line:
            containers.append(json.loads(line))

containers.sort(key=lambda x: ((x.get("disk") or {}).get("actual_disk_gb") or -1), reverse=True)

payload = {
    "version": 2,
    "storage": storage,
    "buffer_gb": buffer_gb,
    "containers": containers,
}

dst_dir = os.path.dirname(os.path.abspath(dst))
fd, tmp_path = tempfile.mkstemp(prefix=".lxc-plan-", suffix=".json", dir=dst_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2)
        f.write("\n")
    os.replace(tmp_path, dst)
finally:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
PY

  rm -f "$tmp_jsonl"
  echo "[OK] Exported JSON to: $out_file"
}

validate_json() {
  require_cmd python3
  local json_file="${1:-$DEFAULT_JSON}"
  [[ -f "$json_file" ]] || { echo "[ERROR] File not found: $json_file"; return 1; }

  python3 - "$json_file" <<'PY'
import json, re, sys

path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except Exception as e:
    print(f"[ERROR] Invalid JSON syntax: {e}", file=sys.stderr)
    sys.exit(1)

if not isinstance(data, dict) or not isinstance(data.get("containers"), list):
    print("[ERROR] Root JSON must be an object containing a 'containers' list.", file=sys.stderr)
    sys.exit(1)

seen_ids = set()
for idx, c in enumerate(data["containers"]):
    if not isinstance(c, dict):
        print(f"[ERROR] containers[{idx}] must be an object.", file=sys.stderr)
        sys.exit(1)

    ctid = c.get("id")
    if type(ctid) is not int:
        print(f"[ERROR] containers[{idx}].id must be an integer.", file=sys.stderr)
        sys.exit(1)
    if ctid in seen_ids:
        print(f"[ERROR] Duplicate container id {ctid}.", file=sys.stderr)
        sys.exit(1)
    seen_ids.add(ctid)

    for sec in ("cpu", "ram", "swap", "disk"):
        if not isinstance(c.get(sec), dict):
            print(f"[ERROR] CT {ctid}: '{sec}' must be an object.", file=sys.stderr)
            sys.exit(1)

    cpu = c["cpu"]
    for k in ("actual_cpu_cores", "recommended_cpu_cores"):
        if type(cpu.get(k)) is not int:
            print(f"[ERROR] CT {ctid}: cpu.{k} must be an integer.", file=sys.stderr)
            sys.exit(1)
    if not (1 <= cpu["recommended_cpu_cores"] <= 256):
        print(f"[ERROR] CT {ctid}: cpu.recommended_cpu_cores out of range (1..256).", file=sys.stderr)
        sys.exit(1)

    ram = c["ram"]
    for k in ("actual_ram_mb", "recommended_ram_mb"):
        if type(ram.get(k)) is not int:
            print(f"[ERROR] CT {ctid}: ram.{k} must be an integer.", file=sys.stderr)
            sys.exit(1)
    if ram["recommended_ram_mb"] < 64:
        print(f"[ERROR] CT {ctid}: ram.recommended_ram_mb must be >= 64.", file=sys.stderr)
        sys.exit(1)

    swap = c["swap"]
    for k in ("actual_swap_mb", "recommended_swap_mb"):
        if type(swap.get(k)) is not int:
            print(f"[ERROR] CT {ctid}: swap.{k} must be an integer.", file=sys.stderr)
            sys.exit(1)
    if swap["recommended_swap_mb"] < 0:
        print(f"[ERROR] CT {ctid}: swap.recommended_swap_mb must be >= 0.", file=sys.stderr)
        sys.exit(1)

    disk = c["disk"]
    act_disk = disk.get("actual_disk_gb")
    if act_disk is not None and type(act_disk) is not int:
        print(f"[ERROR] CT {ctid}: disk.actual_disk_gb must be null or integer.", file=sys.stderr)
        sys.exit(1)

    used_disk = disk.get("actual_disk_used_gb")
    if used_disk is not None and type(used_disk) not in (int, float):
        print(f"[ERROR] CT {ctid}: disk.actual_disk_used_gb must be null or number.", file=sys.stderr)
        sys.exit(1)

    rec_disk = disk.get("recommended_disk_gb")
    if rec_disk is not None and (type(rec_disk) is not int or rec_disk < 1):
        print(f"[ERROR] CT {ctid}: disk.recommended_disk_gb must be null or positive integer.", file=sys.stderr)
        sys.exit(1)

    net = c.get("network")
    if net is not None:
        if not isinstance(net, dict):
            print(f"[ERROR] CT {ctid}: 'network' must be an object.", file=sys.stderr)
            sys.exit(1)
        for k in ("nameserver", "searchdomain"):
            if net.get(k) is not None and not isinstance(net.get(k), str):
                print(f"[ERROR] CT {ctid}: network.{k} must be null or string.", file=sys.stderr)
                sys.exit(1)
        ifaces = net.get("interfaces", [])
        if not isinstance(ifaces, list):
            print(f"[ERROR] CT {ctid}: network.interfaces must be a list.", file=sys.stderr)
            sys.exit(1)
        for i, iface in enumerate(ifaces):
            if not isinstance(iface, dict):
                print(f"[ERROR] CT {ctid}: network.interfaces[{i}] must be an object.", file=sys.stderr)
                sys.exit(1)
            if not re.match(r"^net\d+$", str(iface.get("key", ""))):
                print(f"[ERROR] CT {ctid}: network.interfaces[{i}].key must match net<N>.", file=sys.stderr)
                sys.exit(1)
            mode = iface.get("mode", "static")
            if mode not in ("dhcp", "static", "dhcp6", "static6", "none"):
                print(f"[ERROR] CT {ctid}: invalid network mode '{mode}'.", file=sys.stderr)
                sys.exit(1)

print(f"[OK] JSON valid ({len(data['containers'])} containers).")
PY
}

preview_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  validate_json "$json_file"

  echo ""
  echo "=== Diff Preview (Changes Only: $json_file) ==="
  python3 - "$json_file" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)

containers = sorted(
    data["containers"],
    key=lambda x: ((x.get("disk") or {}).get("actual_disk_gb") or -1),
    reverse=True,
)

changed_rows = []
for c in containers:
    cpu, ram, swap, disk = c["cpu"], c["ram"], c["swap"], c["disk"]
    diffs = []

    if cpu["actual_cpu_cores"] != cpu["recommended_cpu_cores"]:
        diffs.append(f"cpu {cpu['actual_cpu_cores']}->{cpu['recommended_cpu_cores']}")
    if ram["actual_ram_mb"] != ram["recommended_ram_mb"]:
        diffs.append(f"ram {ram['actual_ram_mb']}->{ram['recommended_ram_mb']}MB")
    if swap["actual_swap_mb"] != swap["recommended_swap_mb"]:
        diffs.append(f"swap {swap['actual_swap_mb']}->{swap['recommended_swap_mb']}MB")

    cur_d = disk.get("actual_disk_gb")
    rec_d = disk.get("recommended_disk_gb")
    if cur_d is not None and rec_d is not None and cur_d != rec_d:
        used_d = disk.get("actual_disk_used_gb")
        used_str = f" (used {used_d}G)" if used_d is not None else ""
        action = "EXPAND" if rec_d > cur_d else "SHRINK"
        diffs.append(f"disk {cur_d}G->{rec_d}G [{action}]{used_str}")

    if diffs:
        changed_rows.append((c["id"], str(c["name"]), ", ".join(diffs)))

if not changed_rows:
    print("No changes detected.")
    sys.exit(0)

print(f"{'CTID':<6} {'NAME':<20} CHANGES")
for ctid, name, summary in changed_rows:
    print(f"{ctid:<6} {name[:20]:<20} {summary}")
PY
}

edit_json_table() {
  require_cmd python3
  local json_file="${1:-$DEFAULT_JSON}"
  validate_json "$json_file"

  local work_json
  work_json=$(mktemp)
  cp "$json_file" "$work_json"

  while true; do
    echo ""
    echo "=== JSON Table Editor ($json_file) ==="
    printf "%-6s %-16s %-8s %-10s %-14s %-13s %-17s %-22s\n" \
      "CTID" "NAME" "STATUS" "CPU" "RAM(MB)" "SWAP(MB)" "DISK(GB/USED)" "NET(net0)"
    python3 - "$work_json" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)

containers = sorted(
    data["containers"],
    key=lambda x: ((x.get("disk") or {}).get("actual_disk_gb") or -1),
    reverse=True,
)

for c in containers:
    cpu, ram, swap, disk = c["cpu"], c["ram"], c["swap"], c["disk"]
    cur_d = "N/A" if disk.get("actual_disk_gb") is None else str(disk["actual_disk_gb"])
    rec_d = "N/A" if disk.get("recommended_disk_gb") is None else str(disk["recommended_disk_gb"])
    used_d = "-" if disk.get("actual_disk_used_gb") is None else f"{disk['actual_disk_used_gb']}G"
    ifaces = (c.get("network") or {}).get("interfaces") or []
    net_s = f"{ifaces[0].get('mode','?')}:{ifaces[0].get('ip') or '-'}" if ifaces else "none"
    print(f"{c['id']:<6} {str(c['name'])[:16]:<16} {str(c.get('status',''))[:8]:<8} "
          f"{cpu['actual_cpu_cores']}->{cpu['recommended_cpu_cores']:<6} "
          f"{ram['actual_ram_mb']}->{ram['recommended_ram_mb']:<10} "
          f"{swap['actual_swap_mb']}->{swap['recommended_swap_mb']:<9} "
          f"{cur_d}->{rec_d} ({used_d})  {net_s[:22]}")
PY
    echo ""
    echo "Enter a CTID to edit, 'all' for bulk disk buffer, 's' to save, or 'q' to discard:"
    read -r -p "> " target

    case "$target" in
      q|Q)
        rm -f "$work_json"
        echo "Discarded unsaved table edits."
        return 0
        ;;
      s|S)
        local target_dir tmp_save
        target_dir=$(dirname "$(realpath -m "$json_file")")
        mkdir -p "$target_dir"
        tmp_save=$(mktemp "$target_dir/.lxc-plan-save.XXXXXX")
        cp "$work_json" "$tmp_save"
        if validate_json "$tmp_save" >/dev/null 2>&1; then
          mv "$tmp_save" "$json_file"
          rm -f "$work_json"
          echo "[OK] Saved changes to: $json_file"
          return 0
        else
          rm -f "$tmp_save"
          echo "[ERROR] Validation failed; not overwriting $json_file."
        fi
        ;;
      all|ALL)
        read -r -p "Buffer GB above actual_disk_used_gb (blank to cancel): " buf_in
        if [[ -n "$buf_in" ]]; then
          if python3 - "$work_json" "$buf_in" <<'PY'
import json, math, sys

path = sys.argv[1]
buf = int(sys.argv[2])
if buf < 0 or buf > 2048:
    raise ValueError("Buffer out of range")

with open(path, encoding="utf-8") as f:
    data = json.load(f)

updated = 0
for c in data["containers"]:
    disk = c.get("disk") or {}
    used = disk.get("actual_disk_used_gb")
    if used is not None:
        rec = max(2, math.ceil(float(used)) + buf)
        disk["recommended_disk_gb"] = int(rec)
        updated += 1

data["buffer_gb"] = buf
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print(f"[OK] Updated recommended_disk_gb for {updated} containers (buffer={buf}G).")
PY
          then :
          else
            echo "[WARN] Invalid buffer value."
          fi
        fi
        ;;
      *)
        if ! [[ "$target" =~ ^[0-9]+$ ]]; then
          echo "[WARN] Unknown command or non-numeric CTID."
          continue
        fi

        if ! python3 - "$work_json" "$target" <<'PY' >/dev/null 2>&1
import json, sys
path, ctid = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    data = json.load(f)
sys.exit(0 if any(c["id"] == ctid for c in data["containers"]) else 1)
PY
        then
          echo "[WARN] CT $target not found in JSON."
          continue
        fi

        while true; do
          local summary
          summary=$(python3 - "$work_json" "$target" <<'PY'
import json, sys
path, ctid = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    data = json.load(f)
for c in data["containers"]:
    if c["id"] == ctid:
        cpu, ram, swap, disk = c["cpu"], c["ram"], c["swap"], c["disk"]
        net = c.get("network") or {}
        ifaces = net.get("interfaces") or []
        n0 = ifaces[0] if ifaces else {}
        print(f"{c['name']}|{cpu['actual_cpu_cores']}|{cpu['recommended_cpu_cores']}|"
              f"{ram['actual_ram_mb']}|{ram['recommended_ram_mb']}|"
              f"{swap['actual_swap_mb']}|{swap['recommended_swap_mb']}|"
              f"{disk.get('actual_disk_gb')}|{disk.get('recommended_disk_gb')}|"
              f"{n0.get('mode','none')}|{n0.get('ip') or ''}|{n0.get('gw') or ''}|{net.get('nameserver') or ''}")
        break
PY
)
          IFS='|' read -r ct_name act_cpu rec_cpu act_ram rec_ram act_swap rec_swap act_disk rec_disk n0_mode n0_ip n0_gw dns_ns <<< "$summary"

          echo ""
          echo "--- CT $target ($ct_name) ---"
          echo "  1) cpu     (actual: $act_cpu -> rec: $rec_cpu)"
          echo "  2) ram     (actual: $act_ram -> rec: $rec_ram MB)"
          echo "  3) swap    (actual: $act_swap -> rec: $rec_swap MB)"
          echo "  4) disk    (actual: ${act_disk}G -> rec: ${rec_disk}G)"
          echo "  5) network (net0 mode=$n0_mode, ip=${n0_ip:-none}, gw=${n0_gw:-none}, dns=${dns_ns:-none})"
          echo "  b) back to table"
          read -r -p "Pick element to edit: " elem

          case "$elem" in
            1)
              read -r -p "  recommended_cpu_cores [$rec_cpu]: " val
              val="${val:-$rec_cpu}"
              if python3 - "$work_json" "$target" "$val" <<'PY'
import json, sys
path, ctid, v = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
if not (1 <= v <= 256): raise ValueError
with open(path, encoding="utf-8") as f: d = json.load(f)
for c in d["containers"]:
    if c["id"] == ctid: c["cpu"]["recommended_cpu_cores"] = v; break
with open(path, "w", encoding="utf-8") as f: json.dump(d, f, indent=2); f.write("\n")
PY
              then echo "  [OK] cpu -> $val"; else echo "  [WARN] Invalid CPU cores (1..256)."; fi
              ;;
            2)
              read -r -p "  recommended_ram_mb [$rec_ram]: " val
              val="${val:-$rec_ram}"
              if python3 - "$work_json" "$target" "$val" <<'PY'
import json, sys
path, ctid, v = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
if v < 64: raise ValueError
with open(path, encoding="utf-8") as f: d = json.load(f)
for c in d["containers"]:
    if c["id"] == ctid: c["ram"]["recommended_ram_mb"] = v; break
with open(path, "w", encoding="utf-8") as f: json.dump(d, f, indent=2); f.write("\n")
PY
              then echo "  [OK] ram -> ${val}MB"; else echo "  [WARN] Invalid RAM (>= 64 MB)."; fi
              ;;
            3)
              read -r -p "  recommended_swap_mb [$rec_swap]: " val
              val="${val:-$rec_swap}"
              if python3 - "$work_json" "$target" "$val" <<'PY'
import json, sys
path, ctid, v = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
if v < 0: raise ValueError
with open(path, encoding="utf-8") as f: d = json.load(f)
for c in d["containers"]:
    if c["id"] == ctid: c["swap"]["recommended_swap_mb"] = v; break
with open(path, "w", encoding="utf-8") as f: json.dump(d, f, indent=2); f.write("\n")
PY
              then echo "  [OK] swap -> ${val}MB"; else echo "  [WARN] Invalid swap (>= 0 MB)."; fi
              ;;
            4)
              read -r -p "  recommended_disk_gb [$rec_disk] (or 'null'): " val
              val="${val:-$rec_disk}"
              if python3 - "$work_json" "$target" "$val" <<'PY'
import json, sys
path, ctid, raw = sys.argv[1], int(sys.argv[2]), sys.argv[3].strip().lower()
v = None if raw in ("null", "none") else int(raw)
if v is not None and v < 1: raise ValueError
with open(path, encoding="utf-8") as f: d = json.load(f)
for c in d["containers"]:
    if c["id"] == ctid: c["disk"]["recommended_disk_gb"] = v; break
with open(path, "w", encoding="utf-8") as f: json.dump(d, f, indent=2); f.write("\n")
PY
              then echo "  [OK] disk -> ${val}G"; else echo "  [WARN] Invalid disk GB (>= 1 or null)."; fi
              ;;
            5)
              read -r -p "  net0 mode (dhcp/static/none) [$n0_mode]: " in_mode
              in_mode="${in_mode:-$n0_mode}"
              in_ip="$n0_ip"
              in_gw="$n0_gw"
              if [[ "$in_mode" == "dhcp" ]]; then
                in_ip="dhcp"
                in_gw=""
              elif [[ "$in_mode" == "static" ]]; then
                read -r -p "  net0 ip/cidr [${n0_ip:-192.168.1.50/24}]: " ip_in
                [[ -n "$ip_in" ]] && in_ip="$ip_in"
                read -r -p "  net0 gw [${n0_gw:-192.168.1.1}]: " gw_in
                [[ -n "$gw_in" ]] && in_gw="$gw_in"
              else
                in_ip=""
                in_gw=""
              fi
              read -r -p "  nameserver [${dns_ns:-none}]: " in_ns
              [[ "$in_ns" == "none" ]] && in_ns=""
              [[ -z "$in_ns" ]] && in_ns="$dns_ns"

              python3 - "$work_json" "$target" "$in_mode" "$in_ip" "$in_gw" "$in_ns" <<'PY'
import json, sys
path, ctid, mode, ip, gw, ns = sys.argv[1:]
ctid = int(ctid)
with open(path, encoding="utf-8") as f:
    d = json.load(f)
for c in d["containers"]:
    if c["id"] == ctid:
        net = c.setdefault("network", {"nameserver": None, "searchdomain": None, "interfaces": []})
        net["nameserver"] = ns or None
        ifaces = net.setdefault("interfaces", [])
        if not ifaces:
            ifaces.append({"key": "net0", "name": "eth0", "bridge": "vmbr0", "hwaddr": None,
                           "mode": mode, "ip": ip or None, "gw": gw or None,
                           "ip6": None, "gw6": None, "tag": None, "firewall": 0, "raw": ""})
        else:
            n0 = ifaces[0]
            n0["mode"] = mode
            n0["ip"] = ip or None
            n0["gw"] = gw or None
        break
with open(path, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
PY
              echo "  [OK] network updated for CT $target."
              ;;
            b|B) break ;;
            *) echo "  [WARN] Pick 1-5 or b." ;;
          esac
        done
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
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "Aborted. No changes were made."
    return 0
  fi

  mapfile -t ROWS < <(
    python3 - "$json_file" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)

containers = sorted(
    data["containers"],
    key=lambda x: ((x.get("disk") or {}).get("actual_disk_gb") or -1),
    reverse=True,
)

for c in containers:
    cpu, ram, swap, disk = c["cpu"], c["ram"], c["swap"], c["disk"]
    cur_d = "" if disk.get("actual_disk_gb") is None else str(disk["actual_disk_gb"])
    rec_d = "" if disk.get("recommended_disk_gb") is None else str(disk["recommended_disk_gb"])
    print("|".join([
        str(c["id"]), str(c["name"]),
        str(cpu["actual_cpu_cores"]), str(cpu["recommended_cpu_cores"]),
        str(ram["actual_ram_mb"]), str(ram["recommended_ram_mb"]),
        str(swap["actual_swap_mb"]), str(swap["recommended_swap_mb"]),
        cur_d, rec_d, str(c.get("lv_name") or ""),
    ]))
PY
  )

  for row in "${ROWS[@]}"; do
    IFS='|' read -r ctid name cpu rec_cpu ram rec_ram swap rec_swap cur_disk rec_disk lv_name <<< "$row"
    echo ""
    echo "--------------------------------------------------"
    echo "CT $ctid ($name)"

    if ! pct status "$ctid" >/dev/null 2>&1; then
      echo "  [SKIP] CT $ctid does not exist."
      continue
    fi

    if pct config "$ctid" 2>/dev/null | grep -q '^lock:'; then
      echo "  [SKIP] CT $ctid is locked."
      continue
    fi

    local was_running=0
    if pct status "$ctid" | grep -q "running"; then
      was_running=1
    fi

    cp "/etc/pve/lxc/${ctid}.conf" "${CONF_BAK_DIR}/${ctid}.conf.bak"

    if [[ "$cpu" != "$rec_cpu" || "$ram" != "$rec_ram" || "$swap" != "$rec_swap" ]]; then
      echo "  -> Setting cores=${rec_cpu}, memory=${rec_ram}MB, swap=${rec_swap}MB..."
      pct set "$ctid" -cores "$rec_cpu" -memory "$rec_ram" -swap "$rec_swap"
    fi

    if [[ -n "$rec_disk" && -n "$cur_disk" && "$rec_disk" != "$cur_disk" ]]; then
      if (( rec_disk > cur_disk )); then
        echo "  -> Expanding rootfs online to ${rec_disk}G..."
        pct resize "$ctid" rootfs "${rec_disk}G"
      else
        if pct config "$ctid" | grep -qE '^mp[0-9]+:.*backup=1'; then
          echo "  -> [SKIP SHRINK] Mount point has backup=1 enabled."
          continue
        fi

        echo "  -> Backing up CT $ctid to $BACKUP_DIR..."
        vzdump "$ctid" --mode stop --compress zstd --dumpdir "$BACKUP_DIR"

        local backup_file
        backup_file=$(ls -1t "${BACKUP_DIR}/vzdump-lxc-${ctid}-"*.tar.zst 2>/dev/null | head -n 1 || true)
        [[ -n "$backup_file" && -f "$backup_file" ]] || { echo "  -> [ERROR] Backup missing"; continue; }

        echo "  -> Verifying backup integrity..."
        zstd -t "$backup_file"

        mapfile -t NET_ARGS < <(
          python3 - "$json_file" "$ctid" <<'PY'
import json, sys
path, ctid = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    data = json.load(f)
for c in data["containers"]:
    if c["id"] == ctid:
        net = c.get("network") or {}
        if net.get("nameserver"):
            print(f"--nameserver\n{net['nameserver']}")
        if net.get("searchdomain"):
            print(f"--searchdomain\n{net['searchdomain']}")
        ifaces = net.get("interfaces") or []
        if ifaces:
            n0 = ifaces[0]
            spec = [f"name={n0.get('name') or 'eth0'}"]
            if n0.get("bridge"):
                spec.append(f"bridge={n0['bridge']}")
            if n0.get("hwaddr"):
                spec.append(f"hwaddr={n0['hwaddr']}")
            if n0.get("tag") is not None:
                spec.append(f"tag={n0['tag']}")
            if n0.get("firewall"):
                spec.append(f"firewall={n0['firewall']}")
            mode = n0.get("mode", "static")
            if mode == "dhcp":
                spec.append("ip=dhcp")
            elif mode == "static" and n0.get("ip"):
                spec.append(f"ip={n0['ip']}")
                if n0.get("gw"):
                    spec.append(f"gw={n0['gw']}")
            if n0.get("ip6") == "dhcp":
                spec.append("ip6=dhcp")
            elif n0.get("ip6"):
                spec.append(f"ip6={n0['ip6']}")
                if n0.get("gw6"):
                    spec.append(f"gw6={n0['gw6']}")
            print(f"--{n0.get('key','net0')}\n" + ",".join(spec))
        break
PY
        )

        echo "  -> Restoring CT $ctid to ${rec_disk}G on ${STORAGE}..."
        pct restore "$ctid" "$backup_file" --storage "$STORAGE" --rootfs "${STORAGE}:${rec_disk}" --force "${NET_ARGS[@]}"
        pct set "$ctid" -cores "$rec_cpu" -memory "$rec_ram" -swap "$rec_swap"

        if (( was_running == 1 )); then
          pct start "$ctid"
        fi
      fi
    fi
  done

  echo ""
  echo "=== Final Thin Pool Status ==="
  lvs -a -o lv_name,vg_name,lv_size,data_percent,metadata_percent
}

restore_from_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  preflight_apply
  validate_json "$json_file"

  echo ""
  echo "=== Containers in $json_file ==="
  python3 - "$json_file" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
for c in data["containers"]:
    cpu, ram, swap, disk = c["cpu"], c["ram"], c["swap"], c["disk"]
    disk_gb = disk.get("recommended_disk_gb") or disk.get("actual_disk_gb") or "?"
    ifaces = (c.get("network") or {}).get("interfaces") or []
    net_s = f"{ifaces[0].get('mode')}:{ifaces[0].get('ip') or '-'}" if ifaces else "none"
    print(f"  CT {c['id']:<5} {str(c['name']):<18} status={c.get('status','?'):<8} "
          f"cpu={cpu['recommended_cpu_cores']} ram={ram['recommended_ram_mb']}M "
          f"swap={swap['recommended_swap_mb']}M disk={disk_gb}G net0={net_s}")
PY

  echo ""
  read -r -p "Enter CTID to restore (or blank to cancel): " ctid
  [[ -z "$ctid" ]] && { echo "Cancelled."; return 0; }
  if ! [[ "$ctid" =~ ^[0-9]+$ ]]; then
    echo "[ERROR] Invalid CTID."
    return 1
  fi

  local backup_file
  backup_file=$(ls -1t "${BACKUP_DIR}/vzdump-lxc-${ctid}-"*.tar.zst 2>/dev/null | head -n 1 || true)
  if [[ -z "$backup_file" || ! -f "$backup_file" ]]; then
    echo "[ERROR] No backup found for CT $ctid in $BACKUP_DIR"
    return 1
  fi

  echo "Found backup: $backup_file"
  echo "Verifying backup integrity..."
  zstd -t "$backup_file"

  local meta
  meta=$(python3 - "$json_file" "$ctid" <<'PY'
import json, sys
path, target = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    data = json.load(f)

ct = next((c for c in data["containers"] if c["id"] == target), None)
if not ct:
    sys.exit(1)

cpu, ram, swap, disk = ct["cpu"], ct["ram"], ct["swap"], ct["disk"]
disk_gb = disk.get("recommended_disk_gb")
if disk_gb is None:
    disk_gb = disk.get("actual_disk_gb")
if disk_gb is None:
    sys.exit(2)

net = ct.get("network") or {}
ns = net.get("nameserver") or ""
sd = net.get("searchdomain") or ""
ifaces = net.get("interfaces") or []

def build_spec(iface):
    spec = [f"name={iface.get('name') or 'eth0'}"]
    if iface.get("bridge"):
        spec.append(f"bridge={iface['bridge']}")
    if iface.get("hwaddr"):
        spec.append(f"hwaddr={iface['hwaddr']}")
    if iface.get("tag") is not None:
        spec.append(f"tag={iface['tag']}")
    if iface.get("firewall"):
        spec.append(f"firewall={iface['firewall']}")
    mode = iface.get("mode", "static")
    if mode == "dhcp":
        spec.append("ip=dhcp")
    elif mode == "static" and iface.get("ip"):
        spec.append(f"ip={iface['ip']}")
        if iface.get("gw"):
            spec.append(f"gw={iface['gw']}")
    if iface.get("ip6") == "dhcp":
        spec.append("ip6=dhcp")
    elif iface.get("ip6"):
        spec.append(f"ip6={iface['ip6']}")
        if iface.get("gw6"):
            spec.append(f"gw6={iface['gw6']}")
    return ",".join(spec)

net0_key = ifaces[0].get("key", "net0") if ifaces else "net0"
net0_spec = build_spec(ifaces[0]) if ifaces else ""
extra = [f"{i.get('key')}={build_spec(i)}" for i in ifaces[1:] if i.get("key")]

print("\t".join([
    str(ct.get("status", "stopped")),
    str(cpu["recommended_cpu_cores"]),
    str(ram["recommended_ram_mb"]),
    str(swap["recommended_swap_mb"]),
    str(disk_gb),
    ns,
    sd,
    net0_key,
    net0_spec,
    ";".join(extra),
]))
PY
) || { echo "[ERROR] CT $ctid missing or missing disk size in $json_file"; return 1; }

  IFS=$'\t' read -r orig_status rec_cpu rec_ram rec_swap disk_gb ns sd net0_key net0_spec extra_nets <<< "$meta"

  if [[ -f "/etc/pve/lxc/${ctid}.conf" ]]; then
    cp "/etc/pve/lxc/${ctid}.conf" "${CONF_BAK_DIR}/${ctid}.conf.restore.bak"
  fi

  local -a restore_args=(
    "--storage" "$STORAGE"
    "--rootfs" "${STORAGE}:${disk_gb}"
    "--cores" "$rec_cpu"
    "--memory" "$rec_ram"
    "--swap" "$rec_swap"
    "--force"
  )
  [[ -n "$ns" ]] && restore_args+=("--nameserver" "$ns")
  [[ -n "$sd" ]] && restore_args+=("--searchdomain" "$sd")
  [[ -n "$net0_spec" ]] && restore_args+=("--${net0_key}" "$net0_spec")

  echo ""
  echo "Will restore CT $ctid from:"
  echo "  Backup : $backup_file"
  echo "  Rootfs : ${STORAGE}:${disk_gb}G"
  echo "  Specs  : cores=${rec_cpu}, mem=${rec_ram}MB, swap=${rec_swap}MB"
  echo "  Net0   : ${net0_key}=${net0_spec:-none} (dns=${ns:-none})"
  read -r -p "Overwrite/restore CT $ctid now? [y/N]: " ok
  [[ "$ok" =~ ^[Yy]$ ]] || { echo "Aborted."; return 0; }

  pct restore "$ctid" "$backup_file" "${restore_args[@]}"

  if [[ -n "$extra_nets" ]]; then
    IFS=';' read -ra extras <<< "$extra_nets"
    for entry in "${extras[@]}"; do
      local k="${entry%%=*}"
      local v="${entry#*=}"
      pct set "$ctid" "-${k}" "$v"
    done
  fi

  if [[ "$orig_status" == "running" ]]; then
    read -r -p "Start CT $ctid now? [Y/n]: " start_ans
    if [[ ! "$start_ans" =~ ^[Nn]$ ]]; then
      pct start "$ctid"
    fi
  fi

  echo "[OK] Restore complete for CT $ctid."
}

create_from_json() {
  local json_file="${1:-$DEFAULT_JSON}"
  require_cmd pct
  require_cmd python3
  validate_json "$json_file"
  configure_settings 0

  echo ""
  echo "=== Containers in $json_file ==="
  python3 - "$json_file" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
for c in data["containers"]:
    cpu, ram, swap, disk = c["cpu"], c["ram"], c["swap"], c["disk"]
    disk_gb = disk.get("recommended_disk_gb") or disk.get("actual_disk_gb") or 8
    ifaces = (c.get("network") or {}).get("interfaces") or []
    net_s = f"{ifaces[0].get('mode')}:{ifaces[0].get('ip') or '-'}" if ifaces else "none"
    print(f"  CT {c['id']:<5} {str(c['name']):<18} cpu={cpu['recommended_cpu_cores']} "
          f"ram={ram['recommended_ram_mb']}M swap={swap['recommended_swap_mb']}M "
          f"disk={disk_gb}G net0={net_s}")
PY

  echo ""
  read -r -p "Enter CTID to create from JSON backbone (or blank to cancel): " ctid
  [[ -z "$ctid" ]] && { echo "Cancelled."; return 0; }
  if ! [[ "$ctid" =~ ^[0-9]+$ ]]; then
    echo "[ERROR] Invalid CTID."
    return 1
  fi

  if pct status "$ctid" >/dev/null 2>&1; then
    echo "[ERROR] CT $ctid already exists. Remove it first or choose another ID."
    return 1
  fi

  echo ""
  echo "Available templates on local:"
  pveam list local 2>/dev/null || true
  read -r -p "Template volume ID [$TEMPLATE_DEFAULT]: " tmpl
  tmpl="${tmpl:-$TEMPLATE_DEFAULT}"

  local meta
  meta=$(python3 - "$json_file" "$ctid" <<'PY'
import json, sys
path, target = sys.argv[1], int(sys.argv[2])
with open(path, encoding="utf-8") as f:
    data = json.load(f)

ct = next((c for c in data["containers"] if c["id"] == target), None)
if not ct:
    sys.exit(1)

cpu, ram, swap, disk = ct["cpu"], ct["ram"], ct["swap"], ct["disk"]
disk_gb = disk.get("recommended_disk_gb")
if disk_gb is None:
    disk_gb = disk.get("actual_disk_gb") or 8

unpriv = 1 if ct.get("unprivileged", 1) else 0
net = ct.get("network") or {}
ns = net.get("nameserver") or ""
sd = net.get("searchdomain") or ""
ifaces = net.get("interfaces") or []

def build_spec(iface):
    spec = [f"name={iface.get('name') or 'eth0'}"]
    if iface.get("bridge"):
        spec.append(f"bridge={iface['bridge']}")
    if iface.get("hwaddr"):
        spec.append(f"hwaddr={iface['hwaddr']}")
    if iface.get("tag") is not None:
        spec.append(f"tag={iface['tag']}")
    if iface.get("firewall"):
        spec.append(f"firewall={iface['firewall']}")
    mode = iface.get("mode", "static")
    if mode == "dhcp":
        spec.append("ip=dhcp")
    elif mode == "static" and iface.get("ip"):
        spec.append(f"ip={iface['ip']}")
        if iface.get("gw"):
            spec.append(f"gw={iface['gw']}")
    if iface.get("ip6") == "dhcp":
        spec.append("ip6=dhcp")
    elif iface.get("ip6"):
        spec.append(f"ip6={iface['ip6']}")
        if iface.get("gw6"):
            spec.append(f"gw6={iface['gw6']}")
    return ",".join(spec)

net0_key = ifaces[0].get("key", "net0") if ifaces else "net0"
net0_spec = build_spec(ifaces[0]) if ifaces else ""
extra = [f"{i.get('key')}={build_spec(i)}" for i in ifaces[1:] if i.get("key")]

print("\t".join([
    str(ct.get("name") or f"ct-{target}"),
    str(unpriv),
    str(cpu["recommended_cpu_cores"]),
    str(ram["recommended_ram_mb"]),
    str(swap["recommended_swap_mb"]),
    str(disk_gb),
    ns,
    sd,
    net0_key,
    net0_spec,
    ";".join(extra),
]))
PY
) || { echo "[ERROR] CT $ctid not found in $json_file"; return 1; }

  IFS=$'\t' read -r hostname unpriv rec_cpu rec_ram rec_swap disk_gb ns sd net0_key net0_spec extra_nets <<< "$meta"

  local -a create_args=(
    "--hostname" "$hostname"
    "--cores" "$rec_cpu"
    "--memory" "$rec_ram"
    "--swap" "$rec_swap"
    "--storage" "$STORAGE"
    "--rootfs" "${STORAGE}:${disk_gb}"
    "--unprivileged" "$unpriv"
  )
  [[ -n "$ns" ]] && create_args+=("--nameserver" "$ns")
  [[ -n "$sd" ]] && create_args+=("--searchdomain" "$sd")
  [[ -n "$net0_spec" ]] && create_args+=("--${net0_key}" "$net0_spec")

  echo ""
  echo "Will create CT $ctid ($hostname) from:"
  echo "  Template     : $tmpl"
  echo "  Rootfs       : ${STORAGE}:${disk_gb}G"
  echo "  Specs        : cores=${rec_cpu}, mem=${rec_ram}MB, swap=${rec_swap}MB"
  echo "  Unprivileged : ${unpriv}"
  echo "  Net0         : ${net0_key}=${net0_spec:-none} (dns=${ns:-none})"
  read -r -p "Create CT $ctid now? [y/N]: " ok
  [[ "$ok" =~ ^[Yy]$ ]] || { echo "Aborted."; return 0; }

  pct create "$ctid" "$tmpl" "${create_args[@]}"

  if [[ -n "$extra_nets" ]]; then
    IFS=';' read -ra extras <<< "$extra_nets"
    for entry in "${extras[@]}"; do
      local k="${entry%%=*}"
      local v="${entry#*=}"
      pct set "$ctid" "-${k}" "$v"
    done
  fi

  read -r -p "Start CT $ctid now? [y/N]: " start_ans
  if [[ "$start_ans" =~ ^[Yy]$ ]]; then
    pct start "$ctid"
  fi

  echo "[OK] Created CT $ctid backbone from JSON."
}

prompt_json_path() {
  local current_path="$1"
  local prompt_label="$2"
  local input_path
  read -r -p "$prompt_label [$current_path]: " input_path
  if [[ -n "$input_path" ]]; then
    echo "$input_path"
  else
    echo "$current_path"
  fi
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
      1)
        configure_settings 0
        json_file=$(prompt_json_path "$json_file" "Output JSON path")
        export_json "$json_file"
        ;;
      2)
        json_file=$(prompt_json_path "$json_file" "JSON file to validate")
        preview_json "$json_file" || true
        ;;
      3)
        json_file=$(prompt_json_path "$json_file" "JSON file to apply")
        apply_json "$json_file" || true
        ;;
      4)
        json_file=$(prompt_json_path "$json_file" "JSON file to view/edit")
        edit_json_table "$json_file" || true
        ;;
      5)
        json_file=$(prompt_json_path "$json_file" "JSON file to restore from")
        restore_from_json "$json_file" || true
        ;;
      6)
        json_file=$(prompt_json_path "$json_file" "JSON file to create backbone from")
        create_from_json "$json_file" || true
        ;;
      7)
        configure_settings 1
        json_file="$DEFAULT_JSON"
        ;;
      8) exit 0 ;;
      *) echo "Invalid option." ;;
    esac
  done
}

interactive_menu