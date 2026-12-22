#!/usr/bin/env bash
# 本脚本为「受限子集词法/配置审计 + TLC 机器协议审计 + 参数化变异见证 + 关键前件可达性」的组合，
# 是门禁通过的必要条件；完整证据另需 MAPPING.md 与人工/独立复核。
# 用法:
#   check_tla.sh [--timeout SEC] [--min-distinct N] [--json OUT.json] [--out-dir DIR] <Model.tla | dir> [...]
#   check_tla.sh --explore [--timeout SEC] [--min-distinct N] [--json OUT.json] [--out-dir DIR] <Model.tla | dir> [...]
#   check_tla.sh --selftest [--json OUT.json] [--out-dir DIR]
#   check_tla.sh --version
#   环境变量: TLA_HOME(默认 ~/.local/share/tla), TLA_JAR(可选，覆盖 jar 路径，仍强制校验锁定 SHA-256), TLA_ALLOW_SYSTEM_JAVA=1
# 退出码:
#   0 = 全部 PASS（或 --selftest / --version 成功）
#   1 = 存在 FAIL（混合 FAIL 与 TIMEOUT 时为 1）
#   2 = 用法错误或工具链缺失/校验失败
#   3 = 无 FAIL 但存在 TIMEOUT_BUDGET
#   4 = 仅探索模式（--explore）且全部 EXPLORED
set -u

resolve_script_dir() {
  local src="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os,sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "$src"
    return 0
  fi
  local target="$src"
  while [ -L "$target" ]; do
    local dir
    dir="$(cd -P "$(dirname "$target")" && pwd)"
    target="$(readlink "$target")"
    case "$target" in
      /*) ;;
      *) target="$dir/$target" ;;
    esac
  done
  cd -P "$(dirname "$target")" && pwd
}

SCRIPT_DIR="$(resolve_script_dir "${BASH_SOURCE[0]}")"
SKILL_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TLA_HOME="${TLA_HOME:-$HOME/.local/share/tla}"

TIMEOUT_SEC=120
MIN_DISTINCT=2
EXPLORE_MODE=0
SELFTEST_MODE=0
VERSION_MODE=0
JSON_OUT=""
JSON_SET=0
OUT_DIR=""
TARGETS=()

usage_err() {
  echo "ERROR: $*" >&2
  if [ "$JSON_SET" -eq 1 ] && [ -n "$JSON_OUT" ]; then
    echo "ERROR: previous --json file (if any) at $JSON_OUT is NOT from this run" >&2
  fi
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    --version)
      VERSION_MODE=1
      shift
      ;;
    --explore)
      EXPLORE_MODE=1
      shift
      ;;
    --selftest)
      SELFTEST_MODE=1
      shift
      ;;
    --timeout)
      [ "$#" -ge 2 ] || usage_err "--timeout requires an argument"
      TIMEOUT_SEC="$2"
      shift 2
      ;;
    --min-distinct)
      [ "$#" -ge 2 ] || usage_err "--min-distinct requires an argument"
      MIN_DISTINCT="$2"
      shift 2
      ;;
    --json)
      [ "$#" -ge 2 ] || usage_err "--json requires a path"
      JSON_SET=1
      JSON_OUT="$2"
      if [ -z "$JSON_OUT" ]; then
        usage_err "--json path must not be empty"
      fi
      shift 2
      ;;
    --out-dir)
      [ "$#" -ge 2 ] || usage_err "--out-dir requires a directory path"
      OUT_DIR="$2"
      shift 2
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        TARGETS+=("$1")
        shift
      done
      ;;
    -*)
      usage_err "unknown option or invalid filename: $1"
      ;;
    *)
      TARGETS+=("$1")
      shift
      ;;
  esac
done

case "$TIMEOUT_SEC" in
  ''|*[!0-9]*) usage_err "--timeout must be integer 1..600" ;;
esac
if [ "$TIMEOUT_SEC" -lt 1 ] || [ "$TIMEOUT_SEC" -gt 600 ]; then
  usage_err "--timeout out of range (1..600): $TIMEOUT_SEC"
fi

case "$MIN_DISTINCT" in
  ''|*[!0-9]*) usage_err "--min-distinct must be integer 1..1000000" ;;
esac
if [ "$MIN_DISTINCT" -lt 1 ] || [ "$MIN_DISTINCT" -gt 1000000 ]; then
  usage_err "--min-distinct out of range (1..1000000): $MIN_DISTINCT"
fi

if [ "$VERSION_MODE" -eq 1 ] && [ "$SELFTEST_MODE" -eq 1 ]; then
  usage_err "--version and --selftest are mutually exclusive"
fi
if [ "$EXPLORE_MODE" -eq 1 ] && [ "$SELFTEST_MODE" -eq 1 ]; then
  usage_err "--explore and --selftest are mutually exclusive"
fi
if [ "$VERSION_MODE" -eq 0 ] && [ "$SELFTEST_MODE" -eq 0 ] && [ "${#TARGETS[@]}" -eq 0 ]; then
  usage_err "missing <Model.tla | dir> target"
fi
if [ "$SELFTEST_MODE" -eq 1 ] && [ "${#TARGETS[@]}" -gt 0 ]; then
  usage_err "--selftest takes no positional targets"
fi

# 工具链发现与防篡改校验（先于任何输出，缺失直接 exit 2 不打印半行）
command -v python3 >/dev/null 2>&1 || usage_err "python3 not found"
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN="$(command -v timeout)"
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN="$(command -v gtimeout)"
else
  usage_err "timeout (or gtimeout) not found"
fi

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "ERROR: neither sha256sum nor shasum found" >&2
    return 2
  fi
}

if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  usage_err "neither sha256sum nor shasum found"
fi

query_java_major() {
  local jbin="$1"
  local vtxt maj
  vtxt="$(env -i PATH=/usr/bin:/bin "$jbin" -version 2>&1 || true)"
  maj="$(printf '%s\n' "$vtxt" | awk -F'"' '/version/ { split($2, a, "."); if (a[1] == "1") print a[2]; else print a[1]; exit }')"
  case "$maj" in
    ''|*[!0-9]*) maj=0 ;;
  esac
  printf '%s' "$maj"
}

EXPECTED_JAR_SHA256="b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7"
VERSIONS_FILE="$TLA_HOME/VERSIONS.txt"
JAR_PATH="${TLA_JAR:-$TLA_HOME/tla2tools.jar}"

if [ -n "${TLA_JAR:-}" ]; then
  if [ ! -f "$JAR_PATH" ] || [ -L "$JAR_PATH" ]; then
    usage_err "TLA_JAR missing or symlink at $JAR_PATH"
  fi
  CUR_JAR_SHA256="$(sha256_file "$JAR_PATH")"
  if [ "$CUR_JAR_SHA256" != "$EXPECTED_JAR_SHA256" ]; then
    usage_err "TLA_JAR checksum mismatch at $JAR_PATH (expected $EXPECTED_JAR_SHA256, got $CUR_JAR_SHA256)"
  fi
fi

if [ ! -f "$VERSIONS_FILE" ] || [ -L "$VERSIONS_FILE" ]; then
  usage_err "TLA+ toolchain missing or unverified ($VERSIONS_FILE); run: bash $SCRIPT_DIR/install_toolchain.sh"
fi
if [ ! -f "$JAR_PATH" ] || [ -L "$JAR_PATH" ]; then
  usage_err "tla2tools.jar missing or symlink at $JAR_PATH; run: bash $SCRIPT_DIR/install_toolchain.sh"
fi

read_ver_key() {
  awk -F= -v k="$1" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$VERSIONS_FILE"
}

REC_JAR_SHA256="$(read_ver_key "TLA_JAR_SHA256")"
REC_JAVA_MODE="$(read_ver_key "JAVA_MODE")"
REC_SYS_JAVA="$(read_ver_key "SYSTEM_JAVA_BIN")"
REC_JAVA_SHA256="$(read_ver_key "JAVA_BIN_SHA256")"
REC_LIBJVM_SHA256="$(read_ver_key "LIBJVM_SHA256")"
REC_TLC_VER="$(read_ver_key "TLA2TOOLS_VERSION")"
CUR_JAR_SHA256="$(sha256_file "$JAR_PATH")"

if [ "$CUR_JAR_SHA256" != "$EXPECTED_JAR_SHA256" ] || [ "$CUR_JAR_SHA256" != "$REC_JAR_SHA256" ]; then
  usage_err "tla2tools.jar checksum mismatch at $JAR_PATH; run: bash $SCRIPT_DIR/install_toolchain.sh"
fi

JAVA_BIN=""
JRE_STATUS="unverified"
PREF_JAVA=""
PREF_LIBJVM=""
for cand_java in "$TLA_HOME/jre/bin/java" "$TLA_HOME/jre/Contents/Home/bin/java"; do
  if [ -x "$cand_java" ] && [ -f "$cand_java" ] && [ ! -L "$cand_java" ]; then
    PREF_JAVA="$cand_java"
    break
  fi
done
for cand_lib in \
  "$TLA_HOME/jre/lib/server/libjvm.so" \
  "$TLA_HOME/jre/lib/server/libjvm.dylib" \
  "$TLA_HOME/jre/Contents/Home/lib/server/libjvm.dylib" \
  "$TLA_HOME/jre/Contents/Home/lib/server/libjvm.so"; do
  if [ -f "$cand_lib" ] && [ ! -L "$cand_lib" ]; then
    PREF_LIBJVM="$cand_lib"
    break
  fi
done

if [ -n "$PREF_JAVA" ] && [ -n "$PREF_LIBJVM" ]; then
  CUR_JAVA_SHA256="$(sha256_file "$PREF_JAVA")"
  CUR_LIBJVM_SHA256="$(sha256_file "$PREF_LIBJVM")"
  if [ -z "$REC_JAVA_SHA256" ] || [ "$CUR_JAVA_SHA256" != "$REC_JAVA_SHA256" ]; then
    usage_err "installed JRE java binary checksum mismatch at $PREF_JAVA; run: bash $SCRIPT_DIR/install_toolchain.sh"
  fi
  if [ -n "$REC_LIBJVM_SHA256" ] && [ "$CUR_LIBJVM_SHA256" != "$REC_LIBJVM_SHA256" ]; then
    usage_err "installed JRE libjvm checksum mismatch at $PREF_LIBJVM; run: bash $SCRIPT_DIR/install_toolchain.sh"
  fi
  JAVA_BIN="$PREF_JAVA"
  JRE_STATUS="verified"
elif [ "$REC_JAVA_MODE" = "system" ] && [ -n "$REC_SYS_JAVA" ]; then
  # 受控系统 Java 模式（由 install_toolchain.sh --use-system-java 登记，仍要求 >= 17 与散列校验）
  if [ ! -x "$REC_SYS_JAVA" ] || [ ! -f "$REC_SYS_JAVA" ] || [ -L "$REC_SYS_JAVA" ]; then
    usage_err "registered system java missing or symlinked ($REC_SYS_JAVA); rerun install_toolchain.sh --use-system-java"
  fi
  SYS_MAJ="$(query_java_major "$REC_SYS_JAVA")"
  if [ "$SYS_MAJ" -lt 17 ]; then
    usage_err "registered system java must be >= 17 (got major=$SYS_MAJ): $REC_SYS_JAVA"
  fi
  CUR_JAVA_SHA256="$(sha256_file "$REC_SYS_JAVA")"
  if [ -z "$REC_JAVA_SHA256" ] || [ "$CUR_JAVA_SHA256" != "$REC_JAVA_SHA256" ]; then
    usage_err "registered system java checksum mismatch ($REC_SYS_JAVA); rerun install_toolchain.sh --use-system-java"
  fi
  if [ -n "$REC_LIBJVM_SHA256" ]; then
    SYS_HOME="$(cd "$(dirname "$REC_SYS_JAVA")/.." && pwd)"
    SYS_LIBJVM=""
    for cand_lib in \
      "$SYS_HOME/lib/server/libjvm.so" \
      "$SYS_HOME/lib/server/libjvm.dylib" \
      "$SYS_HOME/jre/lib/amd64/server/libjvm.so" \
      "$SYS_HOME/jre/lib/aarch64/server/libjvm.so"; do
      if [ -f "$cand_lib" ]; then
        SYS_LIBJVM="$cand_lib"
        break
      fi
    done
    if [ -z "$SYS_LIBJVM" ] || [ "$(sha256_file "$SYS_LIBJVM")" != "$REC_LIBJVM_SHA256" ]; then
      usage_err "registered system libjvm mismatch; rerun install_toolchain.sh --use-system-java"
    fi
  fi
  JAVA_BIN="$REC_SYS_JAVA"
  JRE_STATUS="system-verified"
elif [ "${TLA_ALLOW_SYSTEM_JAVA:-0}" = "1" ]; then
  # 显式环境变量放行系统 Java >= 17（标记为 system-unverified 供审计区分）
  CAND_JAVA=""
  if [ -n "${JAVA_HOME:-}" ] && [ -x "${JAVA_HOME}/bin/java" ]; then
    CAND_JAVA="${JAVA_HOME}/bin/java"
  elif command -v java >/dev/null 2>&1; then
    CAND_JAVA="$(command -v java)"
  fi
  if [ -n "$CAND_JAVA" ]; then
    CAND_MAJ="$(query_java_major "$CAND_JAVA")"
    if [ "$CAND_MAJ" -ge 17 ]; then
      JAVA_BIN="$CAND_JAVA"
      JRE_STATUS="system-unverified"
    else
      usage_err "TLA_ALLOW_SYSTEM_JAVA=1 requires java >= 17 (got major=$CAND_MAJ): $CAND_JAVA"
    fi
  fi
else
  # 正式模式/--selftest/--version 默认不回退未校验 PATH java，仅 --explore 允许 PATH java >= 11
  if [ "$EXPLORE_MODE" -eq 1 ] && command -v java >/dev/null 2>&1; then
    CAND_JAVA="$(command -v java)"
    JAVA_MAJOR="$(query_java_major "$CAND_JAVA")"
    if [ "$JAVA_MAJOR" -ge 11 ]; then
      JAVA_BIN="$CAND_JAVA"
      JRE_STATUS="unverified"
    fi
  fi
fi

if [ -z "$JAVA_BIN" ]; then
  usage_err "verified JRE missing under $TLA_HOME/jre; run: bash $SCRIPT_DIR/install_toolchain.sh (or --use-system-java)"
fi

JAVA_VERSION_LINE="$(env -i PATH=/usr/bin:/bin "$JAVA_BIN" -version 2>&1 | awk 'NR==1 {print; exit}')"
if [ -z "$JAVA_VERSION_LINE" ]; then
  usage_err "failed to query java -version from $JAVA_BIN"
fi

if [ "$VERSION_MODE" -eq 1 ]; then
  printf 'java: %s (jre=%s)\n' "$JAVA_VERSION_LINE" "$JRE_STATUS"
  printf 'tla2tools: %s [v1.8.0 Latest, rev 7c00e6c, build 2026.12.16]\n' "${REC_TLC_VER:-TLC2 Version 2026.12.16.022133 (rev: 7c00e6c)}"
  printf 'tla2tools_sha256: %s\n' "$CUR_JAR_SHA256"
  exit 0
fi

WORK_TMP=""
cleanup() {
  if [ -n "$WORK_TMP" ] && [ -d "$WORK_TMP" ]; then
    rm -rf "$WORK_TMP"
  fi
}
trap cleanup EXIT

# Pre-validate --json path type on Bash side before creating temp/evidence dirs (never delete unrelated files).
if [ "$JSON_SET" -eq 1 ] && [ "$VERSION_MODE" -eq 0 ]; then
  if [ -L "$JSON_OUT" ] || { [ -e "$JSON_OUT" ] && [ ! -f "$JSON_OUT" ]; }; then
    usage_err "--json path must be a regular non-symlink file: $JSON_OUT"
  fi
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/check_tla_work.XXXXXX")" || usage_err "failed to create temp dir"
EVIDENCE_AUTO=0
if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/check_tla_evidence.XXXXXX")" || usage_err "failed to create auto out-dir"
  EVIDENCE_AUTO=1
else
  if [ -e "$OUT_DIR" ] && [ ! -d "$OUT_DIR" ]; then
    usage_err "--out-dir exists and is not a directory: $OUT_DIR"
  fi
  if ! mkdir -p "$OUT_DIR"; then
    usage_err "failed to create out-dir: $OUT_DIR"
  fi
fi

export CHECK_TLA_JSON_SET="$JSON_SET"

export CHECK_TLA_SCRIPT_DIR="$SCRIPT_DIR"
export CHECK_TLA_SKILL_ROOT="$SKILL_ROOT"
export CHECK_TLA_TIMEOUT_BIN="$TIMEOUT_BIN"
export CHECK_TLA_JAVA_BIN="$JAVA_BIN"
export CHECK_TLA_JAVA_VER="$JAVA_VERSION_LINE"
export CHECK_TLA_JRE_STATUS="$JRE_STATUS"
export CHECK_TLA_JAR_PATH="$JAR_PATH"
export CHECK_TLA_JAR_SHA256="$CUR_JAR_SHA256"
export CHECK_TLA_TLC_VER="$REC_TLC_VER"
export CHECK_TLA_WORK_TMP="$WORK_TMP"
export CHECK_TLA_OUT_DIR="$OUT_DIR"
export CHECK_TLA_EVIDENCE_AUTO="$EVIDENCE_AUTO"
export CHECK_TLA_TIMEOUT="$TIMEOUT_SEC"
export CHECK_TLA_MIN_DISTINCT="$MIN_DISTINCT"
export CHECK_TLA_EXPLORE="$EXPLORE_MODE"
export CHECK_TLA_SELFTEST="$SELFTEST_MODE"
export CHECK_TLA_JSON_OUT="$JSON_OUT"

python3 - "${TARGETS[@]}" <<'PY'
import hashlib
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid

SCRIPT_DIR = os.environ["CHECK_TLA_SCRIPT_DIR"]
SKILL_ROOT = os.environ["CHECK_TLA_SKILL_ROOT"]
TIMEOUT_BIN = os.environ["CHECK_TLA_TIMEOUT_BIN"]
JAVA_BIN = os.environ["CHECK_TLA_JAVA_BIN"]
JAVA_VER = os.environ["CHECK_TLA_JAVA_VER"]
JRE_STATUS = os.environ["CHECK_TLA_JRE_STATUS"]
JAR_PATH = os.environ["CHECK_TLA_JAR_PATH"]
JAR_SHA256 = os.environ["CHECK_TLA_JAR_SHA256"]
TLC_VER = os.environ["CHECK_TLA_TLC_VER"]
WORK_TMP = os.environ["CHECK_TLA_WORK_TMP"]
OUT_DIR = os.environ["CHECK_TLA_OUT_DIR"]
EVIDENCE_AUTO = os.environ["CHECK_TLA_EVIDENCE_AUTO"] == "1"
DEFAULT_TIMEOUT = int(os.environ["CHECK_TLA_TIMEOUT"])
DEFAULT_MIN_DISTINCT = int(os.environ["CHECK_TLA_MIN_DISTINCT"])
EXPLORE_MODE = os.environ["CHECK_TLA_EXPLORE"] == "1"
SELFTEST_MODE = os.environ["CHECK_TLA_SELFTEST"] == "1"
JSON_OUT = os.environ["CHECK_TLA_JSON_OUT"]
JSON_SET = os.environ.get("CHECK_TLA_JSON_SET", "0") == "1"

MAX_TLA_LINES = 250
MAX_TLA_BYTES = 16384
MAX_TLA_LINE_BYTES = 300
MAX_CFG_LINES = 60
MAX_CFG_BYTES = 16384
MAX_GATE_LINES = 40
MAX_GATE_BYTES = 16384
MAX_TLC_OUT_BYTES = 50 * 1024 * 1024
SANY_TIMEOUT = 60
TLC_WORKERS = 1
MAX_HEAP = "2g"
RUN_ID = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + ("-%d-%s" % (os.getpid(), uuid.uuid4().hex[:8]))
RUN_OUT_DIR = os.path.join(OUT_DIR, RUN_ID)


def check_existing_json_ownership(path):
    """
    Validate an existing regular file targeted by --json:
    - returns ("OWNED_COPY", "") only when valid JSON has tool == "check_tla.sh"
      and is NOT a self-referencing historical authoritative <out_dir>/check_tla.json.
    - returns ("AUTHORITATIVE", reason) when it points at a historical authoritative result (MUST NOT overwrite).
    - returns ("UNRELATED", reason) for anything else (MUST NOT delete/overwrite).
    """
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        return ("UNRELATED", "not a regular file")
    if st.st_size > 32 * 1024 * 1024:
        return ("UNRELATED", "existing file exceeds 32MB")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
        try:
            st2 = os.fstat(fd)
            if not stat.S_ISREG(st2.st_mode) or (st2.st_dev, st2.st_ino) != (st.st_dev, st.st_ino):
                return ("UNRELATED", "file identity changed while inspecting")
            data = os.read(fd, 32 * 1024 * 1024 + 1)
        finally:
            os.close(fd)
        if len(data) > 32 * 1024 * 1024:
            return ("UNRELATED", "existing file exceeds 32MB")
        obj = json.loads(data.decode("utf-8"))
        if not (isinstance(obj, dict) and obj.get("tool") == "check_tla.sh"):
            return ("UNRELATED", "not produced by check_tla.sh")
        real_self = os.path.realpath(path)
        existing_auth = obj.get("authoritative_json")
        if isinstance(existing_auth, str) and existing_auth and os.path.realpath(existing_auth) == real_self:
            return ("AUTHORITATIVE", "refusing to overwrite historical authoritative run JSON: %s" % path)
        existing_out_dir = obj.get("out_dir")
        if isinstance(existing_out_dir, str) and existing_out_dir:
            cand_auth = os.path.realpath(os.path.join(existing_out_dir, "check_tla.json"))
            if real_self == cand_auth:
                return ("AUTHORITATIVE", "refusing to overwrite historical authoritative run JSON: %s" % path)
        return ("OWNED_COPY", "")
    except Exception:
        return ("UNRELATED", "existing file is not valid check_tla.sh JSON")


def validate_json_out_path(path, protected_paths, out_dir):
    """
    Single output management gate for --json:
    - rejects explicit empty string
    - rejects symlinks, directories, non-regular files
    - rejects collisions with any input (.tla/.cfg/.gate) or out_dir
    - rejects overwriting historical authoritative <run_out_dir>/check_tla.json files
    - rejects overwriting pre-existing files not owned by check_tla.sh
    - checks parent directory is writable (creates missing parent directories)
    Returns (ok: bool, err_msg: str).
    """
    if not path:
        return (False, "--json path must not be empty")
    abs_p = os.path.abspath(path)
    real_p = os.path.realpath(abs_p)
    protected_set = set()
    for pp in list(protected_paths) + [out_dir, RUN_OUT_DIR]:
        if pp:
            protected_set.add(os.path.abspath(pp))
            protected_set.add(os.path.realpath(pp))
    if abs_p in protected_set or real_p in protected_set:
        return (False, "--json path collides with input or --out-dir: %s" % path)

    if os.path.lexists(abs_p):
        try:
            st = os.lstat(abs_p)
        except OSError as exc:
            return (False, "cannot stat --json path %s: %s" % (path, exc))
        if stat.S_ISLNK(st.st_mode):
            return (False, "--json path must not be a symlink: %s" % path)
        if not stat.S_ISREG(st.st_mode):
            return (False, "--json path exists and is not a regular file: %s" % path)
        own_kind, own_msg = check_existing_json_ownership(abs_p)
        if own_kind == "AUTHORITATIVE":
            return (False, own_msg)
        if own_kind != "OWNED_COPY":
            return (False, "refusing to overwrite pre-existing unrelated file at --json: %s (%s)" % (path, own_msg))

    parent = os.path.dirname(abs_p) or "."
    try:
        if not os.path.isdir(parent):
            os.makedirs(parent, exist_ok=True)
    except OSError as exc:
        return (False, "failed to create parent directory for --json %s: %s" % (path, exc))
    if not os.access(parent, os.W_OK | os.X_OK):
        return (False, "--json parent directory is not writable: %s" % parent)
    return (True, "")


def write_json_atomic(path, payload):
    abs_path = os.path.abspath(path)
    parent = os.path.dirname(abs_path) or "."
    if not os.path.isdir(parent):
        os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".check_tla_json.", suffix=".tmp", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, indent=2, ensure_ascii=False)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, abs_path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def publish_json_outputs(payload, json_out, json_validated, protected_paths=None):
    """Write authoritative run JSON inside RUN_OUT_DIR, then atomically publish to validated --json."""
    auth_path = os.path.realpath(os.path.join(RUN_OUT_DIR, "check_tla.json"))
    enriched = dict(payload)
    enriched["authoritative_json"] = auth_path
    try:
        write_json_atomic(auth_path, enriched)
    except Exception as exc:
        print("ERROR: failed to write authoritative run JSON %s: %s" % (auth_path, exc), file=sys.stderr)
        if json_out:
            print("ERROR: previous --json file (if any) at %s is STALE and NOT from this run" % json_out, file=sys.stderr)
        return False
    if json_out:
        if not json_validated:
            print("ERROR: --json path not approved for overwrite: %s; authoritative result at %s" % (json_out, auth_path), file=sys.stderr)
            return False
        # Re-check path identity immediately before atomic replace.
        jok, jerr = validate_json_out_path(json_out, protected_paths or [], OUT_DIR)
        if not jok:
            print("ERROR: pre-commit --json check failed (%s); previous file (if any) NOT overwritten; authoritative result at %s" % (jerr, auth_path), file=sys.stderr)
            return False
        try:
            write_json_atomic(json_out, enriched)
        except Exception as exc:
            print("ERROR: failed to write --json %s (%s); previous file (if any) is STALE and NOT from this run; authoritative result at %s" % (json_out, exc, auth_path), file=sys.stderr)
            return False
    return True


def read_regular_file_bounded(path, max_bytes):
    """Validate regular non-symlink file, non-blocking open, re-verify (st_dev, st_ino), enforce hard byte cap."""
    try:
        st = os.lstat(path)
    except OSError as exc:
        return ("MISSING", None, 0, str(exc))
    if stat.S_ISLNK(st.st_mode):
        return ("SYMLINK", None, st.st_size, "symlink forbidden")
    if not stat.S_ISREG(st.st_mode):
        return ("NOT_REGULAR", None, st.st_size, "non-regular file forbidden")
    if st.st_size > max_bytes:
        return ("TOO_LARGE", None, st.st_size, "bytes=%d exceeds hard cap %d" % (st.st_size, max_bytes))
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
    except OSError as exc:
        return ("OPEN_ERR", None, st.st_size, str(exc))
    try:
        st2 = os.fstat(fd)
        if not stat.S_ISREG(st2.st_mode):
            return ("NOT_REGULAR", None, st2.st_size, "non-regular file forbidden")
        if (st2.st_dev, st2.st_ino) != (st.st_dev, st.st_ino):
            return ("IDENTITY_CHANGED", None, st2.st_size, "file identity changed between lstat and open")
        if st2.st_size > max_bytes:
            return ("TOO_LARGE", None, st2.st_size, "bytes=%d exceeds hard cap %d" % (st2.st_size, max_bytes))
        chunks = []
        total = 0
        while True:
            try:
                buf = os.read(fd, min(8192, max_bytes + 1 - total))
            except OSError as exc:
                return ("READ_ERR", None, total, str(exc))
            if not buf:
                break
            total += len(buf)
            if total > max_bytes:
                return ("TOO_LARGE", None, total, "bytes>%d exceeds hard cap %d" % (max_bytes, max_bytes))
            chunks.append(buf)
        return ("OK", b"".join(chunks), total, "")
    finally:
        os.close(fd)

MOD_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
WITNESS_VAL_RE = re.compile(r'^"[A-Za-z][A-Za-z0-9_]{0,31}"$')
FORBIDDEN_OPS = set(["Print", "PrintT", "TLCSet", "TLCGet", "JavaTime", "RandomElement"])
WHITELIST_MODS = set(["Naturals", "Integers", "Sequences", "FiniteSets", "Bags", "TLC"])
FORBIDDEN_CFG_KW = set([
    "VIEW", "SYMMETRY", "CONSTRAINT", "CONSTRAINTS",
    "ACTION_CONSTRAINT", "ACTION_CONSTRAINTS", "ALIAS",
    "POSTCONDITION", "TYPE", "TYPE_CONSTRAINT",
])
ALLOWED_CFG_KW = set([
    "SPECIFICATION", "INIT", "NEXT",
    "INVARIANT", "INVARIANTS",
    "PROPERTY", "PROPERTIES",
    "CONSTANT", "CONSTANTS",
    "CHECK_DEADLOCK",
])
ALL_CFG_KW = ALLOWED_CFG_KW | FORBIDDEN_CFG_KW

REJECTED_WARNINGS = set([2149, 2253, 2255, 2258])
CFG_ERROR_CODES = set([2229, 2230, 2257, 2259, 2272, 2273, 2274, 2280])
MEASURED_DECISIVE_CODES_CLS1 = set([2103, 2107, 2108, 2110, 2112, 2114, 2116, 2132, 2233, 2272, 3002])
KNOWN_DECISIVE_ERRORS = set([
    2103, 2104, 2105, 2106, 2107, 2108, 2109, 2110, 2111, 2112, 2113,
    2114, 2115, 2116, 2117, 2118, 2120, 2123, 2124, 2125, 2132,
    2229, 2230, 2233, 2250, 2251, 2252, 2254, 2256, 2257, 2259, 2260,
    2261, 2265, 2266, 2272, 2273, 2274, 2279, 2280, 3002,
])
KNOWN_INFO_OR_TRACE = set([
    2100, 2101, 2102, 2121, 2122, 2149, 2185, 2186, 2187, 2189, 2190,
    2192, 2193, 2194, 2199, 2200, 2212, 2217, 2218, 2219, 2220, 2253,
    2255, 2258, 2262, 2263, 2264, 2267, 2268, 2269, 2270, 2271, 2401,
])

ACTIVE_PROCS = []


def _sig_handler(signum, frame):
    for p in list(ACTIVE_PROCS):
        try:
            os.killpg(os.getpgid(p.pid), signal.SIGKILL)
        except Exception:
            try:
                p.kill()
            except Exception:
                pass
    sys.exit(128 + signum)


signal.signal(signal.SIGINT, _sig_handler)
signal.signal(signal.SIGTERM, _sig_handler)


def count_physical_lines(raw_bytes):
    if not raw_bytes:
        return 0
    return raw_bytes.count(b"\n") + (0 if raw_bytes.endswith(b"\n") else 1)


def lex_tla(raw_bytes):
    """
    Scan TLA+ source strictly (preserving 1-to-1 character indices with decoded text):
    - Nested (* ... *) comments
    - \\* line comments
    - "..." strings (NO backslash allowed anywhere inside string -> ILLEGAL_LEX)
    - Reject non-ASCII outside comments/strings -> ILLEGAL_LEX
    """
    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError:
        return ("ILLEGAL_LEX", "non-UTF-8 bytes in .tla", "")

    n = len(text)
    i = 0
    block = 0
    out = []
    while i < n:
        ch = text[i]
        two = text[i:i + 2]
        if block > 0:
            if two == "(*":
                block += 1
                out.append("  ")
                i += 2
            elif two == "*)":
                block -= 1
                out.append("  ")
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue

        if two == "(*":
            block += 1
            out.append("  ")
            i += 2
        elif two == "\\*":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == '"':
            out.append('"')
            i += 1
            closed = False
            saw_bs = False
            while i < n:
                sc = text[i]
                if sc == "\n":
                    return ("UNCLOSED_COMMENT_OR_STRING", "newline inside string literal", "")
                if sc == "\\":
                    saw_bs = True
                    out.append(" ")
                    i += 1
                    continue
                if sc == '"':
                    out.append('"')
                    i += 1
                    closed = True
                    break
                out.append(" ")
                i += 1
            if not closed:
                return ("UNCLOSED_COMMENT_OR_STRING", "unclosed string literal at EOF", "")
            if saw_bs:
                return ("ILLEGAL_LEX", "backslash inside string literal is forbidden", "")
        else:
            if ord(ch) > 127:
                return ("ILLEGAL_LEX", "non-ASCII character %r outside comments/strings is forbidden" % ch, "")
            out.append(ch)
            i += 1

    if block > 0:
        return ("UNCLOSED_COMMENT_OR_STRING", "unclosed block comment (* ... *)", "")
    code_only = "".join(out)
    assert len(code_only) == len(text)
    return (None, "", code_only)


def strip_cfg_comments(text):
    n = len(text)
    i = 0
    block = 0
    out = []
    while i < n:
        ch = text[i]
        two = text[i:i + 2]
        if block > 0:
            if two == "(*":
                block += 1
                out.append("  ")
                i += 2
            elif two == "*)":
                block -= 1
                out.append("  ")
                i += 2
            elif ch == "\n":
                out.append("\n")
                i += 1
            else:
                out.append(" ")
                i += 1
            continue
        if two == "(*":
            block += 1
            out.append("  ")
            i += 2
        elif two == "\\*":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == '"':
            out.append('"')
            i += 1
            closed = False
            while i < n:
                sc = text[i]
                if sc == "\n":
                    return (False, "unclosed string in cfg")
                if sc == "\\":
                    return (False, "backslash in cfg string forbidden")
                out.append(sc)
                i += 1
                if sc == '"':
                    closed = True
                    break
            if not closed:
                return (False, "unclosed string in cfg at EOF")
        else:
            out.append(ch)
            i += 1
    if block > 0:
        return (False, "unclosed block comment in cfg")
    return (True, "".join(out))


def check_module_structure(code_only, expected_name):
    header_re = re.compile(r"-{4,}\s*MODULE\s+([A-Za-z_][A-Za-z0-9_]*)\s*-{4,}")
    any_mod_re = re.compile(r"\bMODULE\b")
    footer_re = re.compile(r"(?<![=])={4,}(?![=])")

    headers = list(header_re.finditer(code_only))
    if len(headers) != 1:
        return ("ILLEGAL_LEX", "expected exactly 1 module header, found %d" % len(headers), "", -1)
    h = headers[0]
    if h.group(1) != expected_name:
        return ("ILLEGAL_LEX", "module name %s does not match file name %s" % (h.group(1), expected_name), "", -1)
    if code_only[:h.start()].strip():
        return ("ILLEGAL_LEX", "non-comment content before module header", "", -1)

    footers = list(footer_re.finditer(code_only))
    if len(footers) != 1:
        return ("ILLEGAL_LEX", "expected exactly 1 module footer ====, found %d" % len(footers), "", -1)
    f = footers[0]
    if f.start() < h.end():
        return ("ILLEGAL_LEX", "module footer before header", "", -1)
    if code_only[f.end():].strip():
        return ("ILLEGAL_LEX", "non-comment content after ====", "", -1)

    body = code_only[h.end():f.start()]
    if any_mod_re.search(body):
        return ("ILLEGAL_LEX", "nested or second MODULE keyword inside body", "", -1)

    return (None, "", body, f.start())


def check_forbidden_ops(body):
    for m in re.finditer(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", body):
        ident = m.group(1)
        if ident in FORBIDDEN_OPS:
            return ("FORBIDDEN_OPERATOR", "forbidden operator: %s" % ident)
    return None


def parse_tla_declarations_and_modules(body):
    """
    Parse EXTENDS, INSTANCE, CONSTANT(S), VARIABLE(S), and top-level definitions.
    Enforces:
    - LET ... IN depth tracking (LET definitions stay inside outer definition span/deps)
    - Top-level == only at column 0 and let_depth == 0 (rejects indented top-level == and infix/prefix/postfix operator defs)
    """
    tokens = []
    pos = 0
    n = len(body)
    while pos < n:
        ch = body[pos]
        if ch.isspace():
            pos += 1
            continue
        if ch == '"':
            end = body.find('"', pos + 1)
            tokens.append(("STR", body[pos:end + 1], pos))
            pos = end + 1
            continue
        if body[pos:pos + 2] == "==":
            tokens.append(("DEF", "==", pos))
            pos += 2
            continue
        if ch.isalpha() or ch == "_":
            m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", body[pos:])
            word = m.group(0)
            tokens.append(("ID", word, pos))
            pos += len(word)
            continue
        if ch.isdigit():
            m = re.match(r"[0-9]+", body[pos:])
            tokens.append(("NUM", m.group(0), pos))
            pos += len(m.group(0))
            continue
        tokens.append(("SYM", ch, pos))
        pos += 1

    # Check EXTENDS and INSTANCE
    ext_mods = []
    inst_mods = []
    ti = 0
    nt = len(tokens)
    while ti < nt:
        typ, val, _ = tokens[ti]
        if typ == "ID" and val == "EXTENDS":
            ti += 1
            while ti < nt and tokens[ti][0] == "ID":
                ext_mods.append(tokens[ti][1])
                ti += 1
                if ti < nt and tokens[ti][:2] == ("SYM", ","):
                    ti += 1
                else:
                    break
            continue
        if typ == "ID" and val == "INSTANCE":
            if ti + 1 < nt and tokens[ti + 1][0] == "ID":
                inst_mods.append(tokens[ti + 1][1])
            else:
                return ("ILLEGAL_MODULE", "malformed INSTANCE clause", None)
        ti += 1

    for mod in ext_mods + inst_mods:
        if mod not in WHITELIST_MODS:
            return ("ILLEGAL_MODULE", "non-whitelisted module: %s" % mod, None)

    SECTION_KWS = set([
        "EXTENDS", "CONSTANT", "CONSTANTS", "VARIABLE", "VARIABLES",
        "ASSUME", "ASSUMPTION", "AXIOM", "THEOREM", "LEMMA", "PROPOSITION", "COROLLARY",
        "LOCAL", "INSTANCE", "RECURSIVE",
    ])

    def is_col0(offset):
        return offset > 0 and body[offset - 1] == "\n"

    def is_def_start(idx):
        if idx >= nt or tokens[idx][0] != "ID":
            return False
        if tokens[idx][1] in SECTION_KWS or tokens[idx][1] in ("LET", "IN"):
            return False
        if not is_col0(tokens[idx][2]):
            return False
        if idx + 1 < nt and tokens[idx + 1][0] == "DEF":
            return True
        if idx + 1 < nt and tokens[idx + 1][1] == "(":
            depth = 0
            j = idx + 1
            while j < nt:
                if tokens[j][1] == "(":
                    depth += 1
                elif tokens[j][1] == ")":
                    depth -= 1
                    if depth == 0:
                        return j + 1 < nt and tokens[j + 1][0] == "DEF"
                j += 1
        return False

    def def_end_token_idx(idx):
        if tokens[idx + 1][0] == "DEF":
            return idx + 1
        depth = 0
        j = idx + 1
        while j < nt:
            if tokens[j][1] == "(":
                depth += 1
            elif tokens[j][1] == ")":
                depth -= 1
                if depth == 0:
                    return j + 1
            j += 1
        return -1

    constants = {}
    variables = set()
    defs = {}
    def_spans = []
    valid_top_def_eq_positions = set()

    ti = 0
    depth_paren = depth_brace = depth_bracket = 0
    let_depth = 0
    while ti < nt:
        typ, val, p = tokens[ti]
        if typ == "ID" and val == "LET":
            let_depth += 1
            ti += 1
            continue
        if typ == "ID" and val == "IN":
            if let_depth > 0:
                let_depth -= 1
            ti += 1
            continue

        if typ == "SYM":
            if val == "(": depth_paren += 1
            elif val == ")": depth_paren = max(0, depth_paren - 1)
            elif val == "{": depth_brace += 1
            elif val == "}": depth_brace = max(0, depth_brace - 1)
            elif val == "[": depth_bracket += 1
            elif val == "]": depth_bracket = max(0, depth_bracket - 1)
            ti += 1
            continue

        if typ == "DEF":
            if let_depth == 0 and p not in valid_top_def_eq_positions:
                line_prefix = body[:p].rsplit("\n", 1)[-1]
                if re.match(r"^[A-Za-z_][A-Za-z0-9_]*\s*\[", line_prefix):
                    return ("ILLEGAL_LEX", "function definition f[x \\in S] == is outside supported subset; use f(x) == or [x \\in S |-> ...]", None)
                return ("ILLEGAL_LEX", "top-level '==' must start at col 0 as ID == or ID(args) == (no infix/indented top defs)", None)
            ti += 1
            continue

        if depth_paren == 0 and depth_brace == 0 and depth_bracket == 0 and let_depth == 0:
            if typ == "ID" and val in ("CONSTANT", "CONSTANTS"):
                ti += 1
                while ti < nt:
                    if tokens[ti][0] == "ID" and (tokens[ti][1] in SECTION_KWS or is_def_start(ti)):
                        break
                    if tokens[ti][0] == "ID":
                        cname = tokens[ti][1]
                        if ti + 1 < nt and tokens[ti + 1][1] == "(":
                            constants[cname] = 1
                            d = 0
                            ti += 1
                            while ti < nt:
                                if tokens[ti][1] == "(": d += 1
                                elif tokens[ti][1] == ")":
                                    d -= 1
                                    if d == 0:
                                        ti += 1
                                        break
                                ti += 1
                        else:
                            constants[cname] = 0
                            ti += 1
                        if ti < nt and tokens[ti][1] == ",":
                            ti += 1
                        else:
                            break
                    else:
                        break
                continue

            if typ == "ID" and val in ("VARIABLE", "VARIABLES"):
                ti += 1
                while ti < nt:
                    if tokens[ti][0] == "ID" and (tokens[ti][1] in SECTION_KWS or is_def_start(ti)):
                        break
                    if tokens[ti][0] == "ID":
                        variables.add(tokens[ti][1])
                        ti += 1
                        if ti < nt and tokens[ti][1] == ",":
                            ti += 1
                        else:
                            break
                    else:
                        break
                continue

            if is_def_start(ti):
                dname = tokens[ti][1]
                eq_idx = def_end_token_idx(ti)
                valid_top_def_eq_positions.add(tokens[eq_idx][2])
                if tokens[ti + 1][0] == "DEF":
                    arity = 0
                    bstart = tokens[eq_idx][2] + 2
                else:
                    arity = 1
                    d = 0
                    j = ti + 1
                    while j < eq_idx:
                        if tokens[j][1] == "(": d += 1
                        elif tokens[j][1] == ")": d -= 1
                        elif tokens[j][1] == "," and d == 1: arity += 1
                        j += 1
                    bstart = tokens[eq_idx][2] + 2
                def_spans.append([dname, arity, bstart, None])
                ti = eq_idx + 1
                continue
        ti += 1

    # Boundary positions only at let_depth == 0 and bracket depth == 0
    boundary_positions = []
    depth_paren = depth_brace = depth_bracket = 0
    let_depth = 0
    ti = 0
    while ti < nt:
        typ, val, p = tokens[ti]
        if typ == "ID" and val == "LET":
            let_depth += 1
            ti += 1
            continue
        if typ == "ID" and val == "IN":
            if let_depth > 0:
                let_depth -= 1
            ti += 1
            continue
        if typ == "SYM":
            if val == "(": depth_paren += 1
            elif val == ")": depth_paren = max(0, depth_paren - 1)
            elif val == "{": depth_brace += 1
            elif val == "}": depth_brace = max(0, depth_brace - 1)
            elif val == "[": depth_bracket += 1
            elif val == "]": depth_bracket = max(0, depth_bracket - 1)
        elif depth_paren == 0 and depth_brace == 0 and depth_bracket == 0 and let_depth == 0:
            if typ == "ID" and (val in SECTION_KWS or is_def_start(ti)):
                boundary_positions.append(p)
        ti += 1
    boundary_positions.append(len(body))

    for sp in def_spans:
        bstart = sp[2]
        bend = len(body)
        for bp in boundary_positions:
            if bp >= bstart:
                bend = bp
                break
        dname = sp[0]
        arity = sp[1]
        dbody = body[bstart:bend].strip()
        ids = set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", dbody))
        defs[dname] = {"arity": arity, "body": dbody, "ids": ids}

    return (None, "", {
        "constants": constants,
        "variables": variables,
        "defs": defs,
        "body": body,
        "all_ids": set(re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", body)),
    })


def tokenize_cfg(text):
    tokens = []
    n = len(text)
    i = 0
    line_no = 1
    while i < n:
        ch = text[i]
        if ch == "\n":
            line_no += 1
            i += 1
            continue
        if ch.isspace():
            i += 1
            continue
        if ch == '"':
            j = text.find('"', i + 1)
            tokens.append(("STR", text[i:j + 1], line_no))
            i = j + 1
            continue
        if text[i:i + 2] in ("<-", "<<", ">>", ":>", "@@"):
            tokens.append(("OP", text[i:i + 2], line_no))
            i += 2
            continue
        if ch in ("=", "{", "}", ",", "[", "]", "(", ")"):
            tokens.append(("OP", ch, line_no))
            i += 1
            continue
        if ch == "-" and i + 1 < n and text[i + 1].isdigit():
            m = re.match(r"-[0-9]+", text[i:])
            tokens.append(("INT", m.group(0), line_no))
            i += len(m.group(0))
            continue
        if ch.isdigit():
            m = re.match(r"[0-9]+", text[i:])
            tokens.append(("INT", m.group(0), line_no))
            i += len(m.group(0))
            continue
        if ch.isalpha() or ch == "_":
            m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", text[i:])
            tokens.append(("ID", m.group(0), line_no))
            i += len(m.group(0))
            continue
        return (False, "unexpected char %r in cfg" % ch)
    return (True, tokens)


def parse_cfg_literal(tokens, idx):
    nt = len(tokens)
    if idx >= nt:
        return (False, None, idx, "expected literal")
    typ, val, _ = tokens[idx]
    if typ == "INT":
        return (True, val, idx + 1, "")
    if typ == "STR":
        return (True, val, idx + 1, "")
    if typ == "ID":
        if val in ("TRUE", "FALSE"):
            return (False, None, idx, "boolean literal forbidden in CONSTANT")
        if val in ALL_CFG_KW:
            return (False, None, idx, "keyword %s used as literal" % val)
        return (True, val, idx + 1, "")
    if typ == "OP" and val == "{":
        idx += 1
        items = []
        if idx < nt and tokens[idx][:2] == ("OP", "}"):
            return (True, "{}", idx + 1, "")
        while True:
            ok, item, idx, msg = parse_cfg_literal(tokens, idx)
            if not ok:
                return (False, None, idx, msg)
            items.append(item)
            if idx < nt and tokens[idx][:2] == ("OP", ","):
                idx += 1
                continue
            if idx < nt and tokens[idx][:2] == ("OP", "}"):
                return (True, "{" + ", ".join(items) + "}", idx + 1, "")
            return (False, None, idx, "malformed set literal in CONSTANT")
    if typ == "OP" and val == "<<":
        idx += 1
        items = []
        if idx < nt and tokens[idx][:2] == ("OP", ">>"):
            return (True, "<<>>", idx + 1, "")
        while True:
            ok, item, idx, msg = parse_cfg_literal(tokens, idx)
            if not ok:
                return (False, None, idx, msg)
            items.append(item)
            if idx < nt and tokens[idx][:2] == ("OP", ","):
                idx += 1
                continue
            if idx < nt and tokens[idx][:2] == ("OP", ">>"):
                return (True, "<<" + ", ".join(items) + ">>", idx + 1, "")
            return (False, None, idx, "malformed tuple literal in CONSTANT")
    return (False, None, idx, "disallowed CONSTANT value starting with %s %s" % (typ, val))


def parse_and_audit_cfg(cfg_text, parsed_tla, allow_nodeadlock_inv=False):
    ok, stripped = strip_cfg_comments(cfg_text)
    if not ok:
        return ("ILLEGAL_CFG", stripped, None)
    ok, tokens = tokenize_cfg(stripped)
    if not ok:
        return ("ILLEGAL_CFG", tokens, None)

    nt = len(tokens)
    if nt == 0:
        return ("ILLEGAL_CFG", "empty cfg", None)

    spec_name = None
    init_name = None
    next_name = None
    invariants = []
    properties = []
    constants = {}
    check_deadlock = None

    i = 0
    while i < nt:
        typ, kw, kw_line = tokens[i]
        if typ != "ID" or kw not in ALL_CFG_KW:
            return ("ILLEGAL_CFG", "unknown or misplaced cfg token: %s" % kw, None)
        if kw in FORBIDDEN_CFG_KW:
            return ("ILLEGAL_CFG", "forbidden cfg keyword: %s" % kw, None)
        i += 1

        if kw == "SPECIFICATION":
            if spec_name is not None:
                return ("ILLEGAL_CFG", "duplicate SPECIFICATION", None)
            if i >= nt or tokens[i][0] != "ID" or tokens[i][1] in ALL_CFG_KW:
                return ("ILLEGAL_CFG", "SPECIFICATION missing name", None)
            spec_name = tokens[i][1]
            i += 1
        elif kw == "INIT":
            if init_name is not None:
                return ("ILLEGAL_CFG", "duplicate INIT", None)
            if i >= nt or tokens[i][0] != "ID" or tokens[i][1] in ALL_CFG_KW:
                return ("ILLEGAL_CFG", "INIT missing name", None)
            init_name = tokens[i][1]
            i += 1
        elif kw == "NEXT":
            if next_name is not None:
                return ("ILLEGAL_CFG", "duplicate NEXT", None)
            if i >= nt or tokens[i][0] != "ID" or tokens[i][1] in ALL_CFG_KW:
                return ("ILLEGAL_CFG", "NEXT missing name", None)
            next_name = tokens[i][1]
            i += 1
        elif kw in ("INVARIANT", "INVARIANTS"):
            cnt = 0
            while i < nt and tokens[i][0] == "ID" and tokens[i][1] not in ALL_CFG_KW:
                tok_val, tok_ln = tokens[i][1], tokens[i][2]
                if tok_ln > kw_line and tok_val not in parsed_tla["defs"] and (
                    (i + 1 < nt and tokens[i + 1][2] == tok_ln) or re.match(r"^[A-Z][A-Z0-9_]{2,}$", tok_val)
                ):
                    break
                invariants.append(tok_val)
                i += 1
                cnt += 1
            if cnt == 0:
                return ("ILLEGAL_CFG", "%s missing target name" % kw, None)
        elif kw in ("PROPERTY", "PROPERTIES"):
            cnt = 0
            while i < nt and tokens[i][0] == "ID" and tokens[i][1] not in ALL_CFG_KW:
                tok_val, tok_ln = tokens[i][1], tokens[i][2]
                if tok_ln > kw_line and tok_val not in parsed_tla["defs"] and (
                    (i + 1 < nt and tokens[i + 1][2] == tok_ln) or re.match(r"^[A-Z][A-Z0-9_]{2,}$", tok_val)
                ):
                    break
                properties.append(tok_val)
                i += 1
                cnt += 1
            if cnt == 0:
                return ("ILLEGAL_CFG", "%s missing target name" % kw, None)
        elif kw == "CHECK_DEADLOCK":
            if check_deadlock is not None:
                return ("ILLEGAL_CFG", "duplicate CHECK_DEADLOCK", None)
            if i >= nt or tokens[i][:2] not in (("ID", "TRUE"), ("ID", "FALSE")):
                return ("ILLEGAL_CFG", "CHECK_DEADLOCK must be TRUE or FALSE", None)
            check_deadlock = (tokens[i][1] == "TRUE")
            i += 1
        elif kw in ("CONSTANT", "CONSTANTS"):
            cnt = 0
            while i < nt:
                if tokens[i][0] == "ID" and tokens[i][1] in ALL_CFG_KW:
                    break
                if tokens[i][0] != "ID":
                    return ("ILLEGAL_CFG", "expected constant name in CONSTANT", None)
                cname = tokens[i][1]
                if cname in constants:
                    return ("ILLEGAL_CFG", "duplicate CONSTANT assignment: %s" % cname, None)
                i += 1
                if i >= nt:
                    return ("ILLEGAL_CFG", "incomplete CONSTANT assignment for %s" % cname, None)
                if tokens[i][:2] != ("OP", "="):
                    return ("ILLEGAL_CFG", "CONSTANT %s must use '=' (no <- or overrides)" % cname, None)
                i += 1
                ok_lit, lit_val, i, msg = parse_cfg_literal(tokens, i)
                if not ok_lit:
                    return ("ILLEGAL_CFG", "CONSTANT %s: %s" % (cname, msg), None)
                constants[cname] = lit_val
                cnt += 1
            if cnt == 0:
                return ("ILLEGAL_CFG", "%s missing assignments" % kw, None)

    if spec_name is not None and (init_name is not None or next_name is not None):
        return ("ILLEGAL_CFG", "SPECIFICATION and INIT/NEXT cannot coexist", None)
    if spec_name is None and not (init_name is not None and next_name is not None):
        return ("ILLEGAL_CFG", "must provide either SPECIFICATION or both INIT and NEXT", None)

    if check_deadlock is False and len(properties) == 0 and not allow_nodeadlock_inv:
        return ("ILLEGAL_CFG", "CHECK_DEADLOCK FALSE requires at least one PROPERTY", None)

    tla_consts = parsed_tla["constants"]
    tla_defs = parsed_tla["defs"]
    if spec_name is not None:
        if spec_name not in tla_defs or tla_defs[spec_name]["arity"] != 0:
            return ("ILLEGAL_CFG", "SPECIFICATION %s not defined as 0-arity operator" % spec_name, None)
    else:
        if init_name not in tla_defs or tla_defs[init_name]["arity"] != 0:
            return ("ILLEGAL_CFG", "INIT %s not defined as 0-arity operator" % init_name, None)
        if next_name not in tla_defs or tla_defs[next_name]["arity"] != 0:
            return ("ILLEGAL_CFG", "NEXT %s not defined as 0-arity operator" % next_name, None)

    for cname in constants:
        if cname in tla_defs:
            return ("ILLEGAL_CFG", "cannot assign defined operator %s in CONSTANT" % cname, None)
        if cname not in tla_consts:
            return ("ILLEGAL_CFG", "undeclared constant %s in cfg" % cname, None)
        if tla_consts[cname] != 0:
            return ("ILLEGAL_CFG", "higher-order constant %s cannot be assigned in cfg" % cname, None)
        used = any(cname in d["ids"] for d in tla_defs.values())
        if not used:
            return ("ILLEGAL_CFG", "unconsumed constant %s" % cname, None)

    for cname in tla_consts:
        if cname not in constants:
            return ("ILLEGAL_CFG", "declared constant %s not assigned in cfg" % cname, None)

    return (None, "", {
        "spec": spec_name,
        "init": init_name,
        "next": next_name,
        "invariants": invariants,
        "properties": properties,
        "constants": constants,
        "deadlock_check": True if check_deadlock is None else check_deadlock,
    })


def strip_outer_parens(s):
    s = s.strip()
    while len(s) >= 2 and s[0] == "(" and s[-1] == ")":
        depth = 0
        matched = True
        for idx, ch in enumerate(s):
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and idx < len(s) - 1:
                    matched = False
                    break
        if matched and depth == 0:
            s = s[1:-1].strip()
        else:
            break
    return s


def split_top_op(expr, op):
    """Split expr by top-level binary/prefix separator ('/\\' or '\\/') ignoring parens/brackets/braces/angles/strings."""
    parts = []
    cur = []
    dp = db = dk = da = 0
    i = 0
    n = len(expr)
    olen = len(op)
    while i < n:
        ch = expr[i]
        two = expr[i:i + 2]
        if ch == '"':
            j = expr.find('"', i + 1)
            cur.append(expr[i:j + 1])
            i = j + 1
            continue
        if two == "<<":
            da += 1
            cur.append(two)
            i += 2
            continue
        if two == ">>" and da > 0:
            da -= 1
            cur.append(two)
            i += 2
            continue
        if ch == "(": dp += 1
        elif ch == ")": dp = max(0, dp - 1)
        elif ch == "{": db += 1
        elif ch == "}": db = max(0, db - 1)
        elif ch == "[": dk += 1
        elif ch == "]": dk = max(0, dk - 1)
        if dp == 0 and db == 0 and dk == 0 and da == 0 and expr[i:i + olen] == op:
            part = "".join(cur).strip()
            if part:
                parts.append(strip_outer_parens(part))
            cur = []
            i += olen
            continue
        cur.append(ch)
        i += 1
    tail = "".join(cur).strip()
    if tail:
        parts.append(strip_outer_parens(tail))
    return parts


def expand_disjunct_set(expr, defs, seen=None):
    if seen is None:
        seen = set()
    res = set()
    parts = split_top_op(strip_outer_parens(expr), "\\/")
    for p in parts:
        p = strip_outer_parens(p)
        if IDENT_RE.match(p) and p in defs and defs[p]["arity"] == 0 and p not in seen:
            sub_seen = set(seen)
            sub_seen.add(p)
            sub_parts = split_top_op(strip_outer_parens(defs[p]["body"]), "\\/")
            if len(sub_parts) > 1 or (len(sub_parts) == 1 and IDENT_RE.match(sub_parts[0]) and sub_parts[0] in defs):
                res |= expand_disjunct_set(defs[p]["body"], defs, sub_seen)
            else:
                res.add(p)
        else:
            res.add(p)
    return res


def compute_transitive_deps(defs):
    cache = {}

    def get_deps(sym, stack):
        if sym in cache:
            return cache[sym]
        if sym not in defs or sym in stack:
            return set([sym])
        stack.add(sym)
        res = set(defs[sym]["ids"])
        for dep in list(defs[sym]["ids"]):
            if dep in defs:
                res |= get_deps(dep, stack)
        stack.remove(sym)
        cache[sym] = res
        return res

    for k in defs:
        get_deps(k, set())
    return cache


def check_targets_and_fairness(parsed_tla, cfg_info):
    invs = cfg_info["invariants"]
    props = cfg_info["properties"]
    if not invs and not props:
        return ("NO_CHECK_TARGET", "no INVARIANT or PROPERTY declared in cfg", None)

    defs = parsed_tla["defs"]
    variables = parsed_tla["variables"]
    trans_deps = compute_transitive_deps(defs)

    for tgt in invs + props:
        if tgt not in defs or defs[tgt]["arity"] != 0:
            return ("TRIVIAL_TARGET", "target %s not defined as 0-arity operator" % tgt, None)
        if strip_outer_parens(defs[tgt]["body"]) == "TRUE":
            return ("TRIVIAL_TARGET", "target %s is trivially TRUE" % tgt, None)
        tdeps = trans_deps.get(tgt, set())
        if not (tdeps & variables) and (tdeps & set(parsed_tla["constants"].keys())):
            return ("TRIVIAL_TARGET", "target %s references only constants and no state variables" % tgt, None)

    spec_init = cfg_info["init"]
    spec_next = cfg_info["next"]
    fair_actions = []

    if cfg_info["spec"] is not None:
        sname = cfg_info["spec"]
        if sname not in defs or defs[sname]["arity"] != 0:
            return ("ILLEGAL_FAIRNESS", "SPECIFICATION %s not defined" % sname, None)
        conjuncts = split_top_op(defs[sname]["body"], "/\\")
        init_c = None
        next_c = None
        for cj in conjuncts:
            if IDENT_RE.match(cj):
                if init_c is not None:
                    return ("ILLEGAL_FAIRNESS", "unexpected extra conjunct %s in Spec" % cj, None)
                init_c = cj
                continue
            m_next = re.match(r"^\[\]\[\s*([A-Za-z_][A-Za-z0-9_]*)\s*\]\s*_([A-Za-z_][A-Za-z0-9_]*|<<[^>]+>>)$", cj)
            if m_next:
                if next_c is not None:
                    return ("ILLEGAL_FAIRNESS", "duplicate [][Next]_vars in Spec", None)
                next_c = m_next.group(1)
                continue
            m_fair = re.match(r"^(WF|SF)_([A-Za-z_][A-Za-z0-9_]*|<<[^>]+>>)\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)$", cj)
            if m_fair:
                fair_actions.append((m_fair.group(1), m_fair.group(2), m_fair.group(3)))
                continue
            return ("ILLEGAL_FAIRNESS", "disallowed conjunct in Spec: %s" % cj, None)

        if init_c is None or next_c is None:
            return ("ILLEGAL_FAIRNESS", "Spec must contain Init and [][Next]_vars", None)
        if init_c not in defs or defs[init_c]["arity"] != 0:
            return ("ILLEGAL_CFG", "Init %s in Spec not defined as 0-arity operator" % init_c, None)
        if next_c not in defs or defs[next_c]["arity"] != 0:
            return ("ILLEGAL_CFG", "Next %s in Spec not defined as 0-arity operator" % next_c, None)

        next_disj = expand_disjunct_set(defs[next_c]["body"], defs)
        for _, vsub, act in fair_actions:
            if act not in defs or defs[act]["arity"] != 0:
                return ("ILLEGAL_FAIRNESS", "fairness action %s not defined as 0-arity operator" % act, None)
            if act == next_c or strip_outer_parens(defs[act]["body"]) == next_c:
                return ("ILLEGAL_FAIRNESS", "coarse fairness on Next (%s) is forbidden" % act, None)
            act_disj = expand_disjunct_set(defs[act]["body"], defs)
            if len(next_disj) >= 2 and act_disj == next_disj:
                return ("ILLEGAL_FAIRNESS", "coarse fairness alias %s has same disjuncts as Next (%s)" % (act, next_c), None)
            if "Mutation" in vsub:
                return ("ILLEGAL_WITNESS", "Mutation cannot appear in fairness vars", None)
        spec_init = init_c
        spec_next = next_c

    return (None, "", {
        "spec_init": spec_init,
        "spec_next": spec_next,
        "fair_actions": fair_actions,
        "trans_deps": trans_deps,
    })


def parse_and_audit_gate(gate_text, parsed_tla, cfg_info, spec_info, explore):
    all_targets = list(cfg_info["invariants"]) + list(cfg_info["properties"])
    if gate_text is None:
        if explore:
            return (None, "", {
                "witnesses": [], "reaches": [], "unwitnessed": [],
                "targets_witnessed_str": "NA", "unwitnessed_str": "none",
            })
        return ("NO_WITNESS", "missing .gate file in formal mode", None)

    witnesses = []
    reaches = []
    unwitnessed = []
    witnessed_targets = set()

    for raw_line in gate_text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if parts[0] == "WITNESS":
            if len(parts) != 3:
                return ("ILLEGAL_WITNESS", "malformed WITNESS line: %s" % line, None)
            mval, target = parts[1], parts[2]
            if mval == '"None"' or not WITNESS_VAL_RE.match(mval):
                return ("ILLEGAL_WITNESS", "WITNESS value %r must match ^[A-Za-z][A-Za-z0-9_]{0,31}$ in double quotes and not be \"None\"" % mval, None)
            if target == "DEADLOCK":
                if not cfg_info["deadlock_check"]:
                    return ("ILLEGAL_WITNESS", "WITNESS DEADLOCK requires CHECK_DEADLOCK TRUE", None)
            elif target.startswith("INVARIANT:"):
                tname = target[len("INVARIANT:"):]
                if tname not in cfg_info["invariants"]:
                    return ("ILLEGAL_WITNESS", "WITNESS target %s not in main cfg INVARIANT" % target, None)
                witnessed_targets.add(tname)
            elif target.startswith("PROPERTY:"):
                tname = target[len("PROPERTY:"):]
                if tname not in cfg_info["properties"]:
                    return ("ILLEGAL_WITNESS", "WITNESS target %s not in main cfg PROPERTY" % target, None)
                witnessed_targets.add(tname)
            else:
                return ("ILLEGAL_WITNESS", "invalid WITNESS target: %s" % target, None)
            witnesses.append((mval, target))
        elif parts[0] == "UNWITNESSED":
            if len(parts) != 2 or parts[1] not in all_targets:
                return ("ILLEGAL_WITNESS", "UNWITNESSED target must exist in main cfg INVARIANT/PROPERTY: %s" % line, None)
            if parts[1] not in unwitnessed:
                unwitnessed.append(parts[1])
        elif parts[0] == "REACH":
            if len(parts) != 2 or not IDENT_RE.match(parts[1]):
                return ("ILLEGAL_WITNESS", "malformed REACH line: %s" % line, None)
            pred = parts[1]
            if pred not in parsed_tla["defs"] or parsed_tla["defs"][pred]["arity"] != 0:
                return ("ILLEGAL_WITNESS", "REACH predicate %s not defined in module" % pred, None)
            reaches.append(pred)
        else:
            return ("ILLEGAL_WITNESS", "unknown .gate directive: %s" % parts[0], None)

    for uw in unwitnessed:
        if uw in witnessed_targets:
            return ("ILLEGAL_WITNESS", "target %s cannot be both WITNESSed and UNWITNESSED" % uw, None)

    if not explore:
        if len(witnessed_targets) == 0:
            return ("NO_WITNESS", "formal mode requires at least 1 non-DEADLOCK INVARIANT/PROPERTY WITNESS", None)
        missing_cov = [t for t in all_targets if t not in witnessed_targets and t not in unwitnessed]
        if missing_cov:
            return ("NO_WITNESS", "target(s) missing WITNESS or explicit UNWITNESSED declaration: %s" % ",".join(missing_cov), None)
        if not cfg_info["deadlock_check"]:
            if not any(p in witnessed_targets for p in cfg_info["properties"]):
                return ("NO_WITNESS", "CHECK_DEADLOCK FALSE requires at least 1 witnessed PROPERTY", None)

    if witnesses:
        if "Mutation" not in cfg_info["constants"]:
            return ("ILLEGAL_WITNESS", "WITNESS requires CONSTANT Mutation in .tla and .cfg", None)
        if cfg_info["constants"]["Mutation"] != '"None"':
            return ("ILLEGAL_CFG", 'Mutation in main cfg must be "None"', None)

    trans_deps = spec_info["trans_deps"]
    init_op = spec_info["spec_init"]
    defs = parsed_tla["defs"]

    always_forbidden_roots = list(cfg_info["properties"]) + list(reaches)
    if init_op:
        always_forbidden_roots.append(init_op)
    for _, _, act in spec_info["fair_actions"]:
        always_forbidden_roots.append(act)

    for root in always_forbidden_roots:
        if "Mutation" in trans_deps.get(root, set()):
            return ("ILLEGAL_WITNESS", "Mutation must not appear in %s or its dependencies" % root, None)

    next_op = spec_info["spec_next"]
    is_stateless = False
    if next_op in defs and "Mutation" not in trans_deps.get(next_op, set()):
        next_body_clean = strip_outer_parens(defs[next_op]["body"])
        m_unch = re.match(r"^UNCHANGED\s*(<<([^>]*)>>|([A-Za-z_][A-Za-z0-9_]*))\s*$", next_body_clean)
        if m_unch:
            var_set = parsed_tla["variables"]
            if m_unch.group(2) is not None:
                items = [x.strip() for x in m_unch.group(2).split(",") if x.strip()]
                is_stateless = bool(items) and set(items) == var_set
            else:
                ident = m_unch.group(3)
                if ident in var_set and len(var_set) == 1:
                    is_stateless = True
                elif ident in defs and defs[ident]["arity"] == 0:
                    v_body = strip_outer_parens(defs[ident]["body"])
                    m_tuple = re.match(r"^<<([^>]*)>>$", v_body)
                    if m_tuple:
                        items = [x.strip() for x in m_tuple.group(1).split(",") if x.strip()]
                        is_stateless = bool(items) and set(items) == var_set

    for inv in cfg_info["invariants"]:
        if is_stateless:
            if inv in defs and "Mutation" in defs[inv]["ids"]:
                return ("ILLEGAL_WITNESS", "Mutation must not appear directly in invariant %s" % inv, None)
            if inv in defs:
                direct_ops = [d for d in defs[inv]["ids"] if d in defs]
                controlled_t = [d for d in direct_ops if "Mutation" in trans_deps.get(d, set())]
                uncontrolled_u = [d for d in direct_ops if "Mutation" not in trans_deps.get(d, set())]
                if controlled_t:
                    if not uncontrolled_u:
                        return ("ILLEGAL_WITNESS", "stateless invariant %s has controlled op %s without uncontrolled reference U" % (inv, controlled_t), None)
                    u_set = set(uncontrolled_u)
                    for t_op in controlled_t:
                        overlap = trans_deps.get(t_op, set()) & u_set
                        if overlap:
                            return ("ILLEGAL_WITNESS", "stateless controlled op %s cannot call uncontrolled reference %s" % (t_op, sorted(overlap)), None)
        else:
            if "Mutation" in trans_deps.get(inv, set()):
                return ("ILLEGAL_WITNESS", "Mutation must not appear in stateful invariant %s or its dependencies" % inv, None)

    tw_str = "%d/%d" % (len(witnessed_targets), len(all_targets))
    uw_str = ",".join(unwitnessed) if unwitnessed else "none"
    return (None, "", {
        "witnesses": witnesses,
        "reaches": reaches,
        "unwitnessed": unwitnessed,
        "targets_witnessed_str": tw_str,
        "unwitnessed_str": uw_str,
    })


def parse_tlc_tool_output(raw_text, rc, check_vacuous=True):
    if len(raw_text.encode("utf-8", "replace")) > MAX_TLC_OUT_BYTES:
        return {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "output exceeded 50MB"}

    lines = raw_text.splitlines()
    stack = []
    frames = []
    in_sany = False
    saw_sany_start = False

    for lineno, line in enumerate(lines, 1):
        m_start = re.match(r"^@!@!@STARTMSG (\d+):(\d+) @!@!@$", line)
        m_end = re.match(r"^@!@!@ENDMSG (\d+) @!@!@$", line)
        if m_start:
            code = int(m_start.group(1))
            cls = int(m_start.group(2))
            if code == 2219:
                in_sany = False
            stack.append({"code": code, "cls": cls, "lines": []})
        elif m_end:
            code = int(m_end.group(1))
            if not stack or stack[-1]["code"] != code:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "mismatched ENDMSG %d at line %d" % (code, lineno)}
            fr = stack.pop()
            fr["text"] = "\n".join(fr["lines"])
            if "@!@!@" in fr["text"]:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "protocol marker inside frame %d" % code}
            frames.append(fr)
            if code == 2220 and not saw_sany_start:
                in_sany = True
                saw_sany_start = True
        elif stack:
            stack[-1]["lines"].append(line)
        else:
            if line.strip():
                if in_sany:
                    if "@!@!@" in line:
                        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "marker injection in SANY block"}
                else:
                    return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "non-whitespace outside frames at line %d" % lineno}

    if stack:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unclosed STARTMSG frame %d" % stack[-1]["code"]}
    if not frames:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "no -tool frames found"}

    distinct = 0
    generated = 0
    depth = 0
    queue_left = None
    success_frames = 0
    finished_frames = 0
    start_frames = 0
    stats_frames = 0
    start_idx = -1
    success_idx = -1
    stats_idx = -1
    finished_idx = -1
    stats_tuples = set()
    error_frames = []
    rejected_warn_frames = []
    unknown_frames = []
    has_2122 = False
    has_2218 = False
    back_state_nums = []
    state_frame_count = 0

    for idx, fr in enumerate(frames):
        c = fr["code"]
        cls = fr["cls"]
        txt = fr["text"]
        if c not in KNOWN_DECISIVE_ERRORS and c not in KNOWN_INFO_OR_TRACE:
            unknown_frames.append(fr)
        if c in MEASURED_DECISIVE_CODES_CLS1 and cls != 1:
            return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unexpected class %d for decisive code %d" % (cls, c)}
        if c == 2185:
            if cls != 0:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unexpected class %d for lifecycle frame 2185" % cls}
            start_frames += 1
            start_idx = idx
        elif c == 2193:
            if cls != 0:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unexpected class %d for lifecycle frame 2193" % cls}
            success_frames += 1
            success_idx = idx
        elif c == 2186:
            if cls != 0:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unexpected class %d for lifecycle frame 2186" % cls}
            finished_frames += 1
            finished_idx = idx
        elif c == 2199:
            if cls != 0:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unexpected class %d for stats frame 2199" % cls}
            stats_frames += 1
            stats_idx = idx
            m = re.search(r"(\d+)\s+states generated,\s+(\d+)\s+distinct states found,\s+(\d+)\s+states left on queue", txt)
            if not m:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "malformed 2199 stats frame"}
            generated = int(m.group(1))
            distinct = int(m.group(2))
            queue_left = int(m.group(3))
            stats_tuples.add((generated, distinct, queue_left))
        elif c == 2190 and distinct == 0:
            m = re.search(r"Finished computing initial states:\s+(\d+)\s+distinct state", txt)
            if m:
                distinct = int(m.group(1))
        elif c == 2194:
            m = re.search(r"depth of the complete state graph search is (\d+)", txt)
            if m:
                depth = int(m.group(1))
        elif c == 2217:
            state_frame_count += 1
        elif c == 2122:
            has_2122 = True
            m_bs = re.match(r"^\s*(\d+)\s*:", txt)
            if not m_bs:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "malformed 2122 back-state"}
            back_state_nums.append(int(m_bs.group(1)))
        elif c == 2218:
            has_2218 = True

        if c in REJECTED_WARNINGS:
            rejected_warn_frames.append(fr)
        elif cls == 1:
            error_frames.append(fr)

    if start_frames > 1 or finished_frames > 1 or stats_frames > 1 or len(stats_tuples) > 1:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "duplicate or conflicting lifecycle/stats frames"}

    if unknown_frames and (any(u["cls"] == 1 for u in unknown_frames) or success_frames == 0):
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unknown decisive frame %d" % unknown_frames[0]["code"]}

    if success_frames > 1:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "multiple 2193 success frames"}
    if success_frames == 1 and error_frames:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "2193 success coexists with error frames"}
    if success_frames == 1 and (rc != 0 or finished_frames == 0 or queue_left is None or queue_left != 0):
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "2193 with bad rc/finished/queue_left"}
    if success_frames == 1 and (start_frames != 1 or not (start_idx < success_idx < finished_idx)):
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "invalid lifecycle frame order (expected 2185 < 2193 < 2186)"}
    if success_frames == 1 and (stats_frames != 1 or not (start_idx < stats_idx < finished_idx)):
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "invalid stats frame order (expected 2185 < 2199 < 2186)"}

    for fr in error_frames:
        if fr["code"] in (2107, 2108):
            body_lines = [l for l in fr["text"].splitlines()[1:] if l.strip()]
            if not body_lines:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "empty initial-state trace in %d" % fr["code"]}
        if fr["code"] == 2116:
            if not (has_2122 or has_2218):
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "2116 temporal violation missing 2122/2218 cycle/stutter"}
            if has_2122:
                if any(bn < 1 or bn > state_frame_count for bn in back_state_nums):
                    return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "2122 back-state index out of range"}

    vacuous_codes = any(fr["code"] in (2118, 2256, 2233) for fr in error_frames)
    if check_vacuous and (vacuous_codes or (not error_frames and distinct == 0)):
        return {
            "verdict": "FAIL", "reason": "VACUOUS_STATES",
            "distinct": distinct, "generated": generated, "depth": depth,
            "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0,
        }

    if rejected_warn_frames:
        return {
            "verdict": "FAIL", "reason": "TLC_WARNING_REJECTED",
            "distinct": distinct, "generated": generated, "depth": depth,
            "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0,
        }

    if error_frames:
        for fr in error_frames:
            if fr["code"] in (2107, 2110):
                m = re.search(r"Invariant\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated", fr["text"])
                vname = m.group(1) if m else ""
                return {
                    "verdict": "FAIL", "reason": "VIOLATION_INVARIANT",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": vname, "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                }
            if fr["code"] == 2114:
                return {
                    "verdict": "FAIL", "reason": "DEADLOCK",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": "DEADLOCK", "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                }
            if fr["code"] == 2116:
                m = re.search(r"Temporal property\s+([A-Za-z_][A-Za-z0-9_]*)\s+was violated", fr["text"])
                vname = m.group(1) if m else ""
                return {
                    "verdict": "FAIL", "reason": "VIOLATION_TEMPORAL",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": vname, "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                }
            if fr["code"] == 2112:
                m = re.search(r"Action property\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated", fr["text"])
                vname = m.group(1) if m else ""
                return {
                    "verdict": "FAIL", "reason": "VIOLATION_TEMPORAL",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": vname, "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                }
            if fr["code"] in CFG_ERROR_CODES:
                return {
                    "verdict": "FAIL", "reason": "ILLEGAL_CFG",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": "", "has_2122": False, "has_2218": False,
                    "state_frame_count": state_frame_count,
                }
            if fr["code"] == 3002:
                return {
                    "verdict": "FAIL", "reason": "SANY_ERROR",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": "", "has_2122": False, "has_2218": False,
                    "state_frame_count": 0,
                }
        return {
            "verdict": "FAIL", "reason": "TLC_ERROR",
            "distinct": distinct, "generated": generated, "depth": depth,
            "violated_name": "", "has_2122": has_2122, "has_2218": has_2218,
            "state_frame_count": state_frame_count,
        }

    if success_frames != 1 or rc != 0:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "missing 2193 or bad rc=%d" % rc}

    return {
        "verdict": "PASS", "reason": "OK",
        "distinct": distinct, "generated": generated, "depth": depth,
        "violated_name": "", "has_2122": False, "has_2218": False,
        "state_frame_count": 0,
    }


def extract_progress_hint(raw_text):
    """Extract last TLC Progress(...), state-count, or initial-state hint for timeout diagnostics."""
    matches = re.findall(r"Progress\([^)]*\)[^\n]*", raw_text)
    if matches:
        return matches[-1].strip()
    stat_matches = re.findall(r"\d+\s+states generated,\s+\d+\s+distinct states found[^\n]*", raw_text)
    if stat_matches:
        return stat_matches[-1].strip()
    init_matches = re.findall(r"Finished computing initial states:\s+\d+\s+distinct state[^\n]*", raw_text)
    if init_matches:
        return init_matches[-1].strip()
    comp_matches = re.findall(r"Computed\s+\d+\s+initial states[^\n]*", raw_text)
    if comp_matches:
        return comp_matches[-1].strip()
    return ""


def scan_partial_tlc_violation(raw_text):
    """
    Strictly scan a timed-out/truncated TLC -tool log before considering TIMEOUT_BUDGET.
    - Closed violation/error/rejected-warning frames -> FAIL with mapped reason (non-downgradable).
    - Unclosed error/violation/warning/trace-header frames -> FAIL (TLC_ERROR / TLC_WARNING_REJECTED), non-downgradable.
    - Mismatched frame pairing or protocol marker injection -> FAIL (OUTPUT_TAMPER), non-downgradable.
    - Returns dict {"verdict": "FAIL", ...} if non-downgradable, or {"has_start": bool, "has_search_progress": bool} otherwise.
    """
    stack = []
    frames = []
    open_error_headers = []
    mismatched = None
    marker_injection = None
    in_sany = False
    saw_sany_start = False

    def _is_non_downgradable_header(code, cls):
        return (
            cls == 1
            or code in REJECTED_WARNINGS
            or code in CFG_ERROR_CODES
            or code in (2107, 2108, 2110, 2112, 2114, 2116, 2121, 2264, 3002)
            or (code in MEASURED_DECISIVE_CODES_CLS1)
        )

    for lineno, line in enumerate(raw_text.splitlines(), 1):
        m_start = re.match(r"^@!@!@STARTMSG (\d+):(\d+) @!@!@$", line)
        m_end = re.match(r"^@!@!@ENDMSG (\d+) @!@!@$", line)
        if m_start:
            code = int(m_start.group(1))
            cls = int(m_start.group(2))
            if code == 2219:
                in_sany = False
            fr = {"code": code, "cls": cls, "start_line": lineno, "lines": []}
            if _is_non_downgradable_header(code, cls):
                open_error_headers.append(fr)
            stack.append(fr)
        elif m_end:
            code = int(m_end.group(1))
            if not stack or stack[-1]["code"] != code:
                mismatched = (code, lineno)
                break
            fr = stack.pop()
            fr["text"] = "\n".join(fr["lines"])
            if "@!@!@" in fr["text"]:
                marker_injection = (code, lineno)
                break
            frames.append(fr)
            if code == 2220 and not saw_sany_start:
                in_sany = True
                saw_sany_start = True
        elif stack:
            stack[-1]["lines"].append(line)
        else:
            if line.strip() and "@!@!@" in line:
                marker_injection = (0, lineno)
                break

    has_2122 = any(fr["code"] == 2122 for fr in frames)
    has_2218 = any(fr["code"] == 2218 for fr in frames)
    state_frame_count = sum(1 for fr in frames if fr["code"] == 2217)
    ph = extract_progress_hint(raw_text)

    def _fail_info(reason, code, detail_prefix, vname=""):
        detail = detail_prefix
        if ph:
            detail += "; progress_hint: " + ph
        return {
            "verdict": "FAIL",
            "reason": reason,
            "detail": detail,
            "progress_hint": ph,
            "distinct": 0,
            "generated": 0,
            "depth": 0,
            "violated_name": vname,
            "has_2122": has_2122,
            "has_2218": has_2218,
            "state_frame_count": state_frame_count,
        }

    if marker_injection is not None:
        return _fail_info(
            "OUTPUT_TAMPER", marker_injection[0],
            "protocol marker corruption in frame %d at line %d before timeout" % marker_injection,
        )
    if mismatched is not None:
        return _fail_info(
            "OUTPUT_TAMPER", mismatched[0],
            "mismatched ENDMSG %d at line %d before timeout" % mismatched,
        )

    # 1) Check closed frames for decisive violations / warnings / errors.
    for fr in frames:
        c = fr["code"]
        txt = fr["text"]
        if c in REJECTED_WARNINGS:
            return _fail_info("TLC_WARNING_REJECTED", c, "rejected warning frame %d at line %d before timeout" % (c, fr["start_line"]))
        if c in (2107, 2110):
            m = re.search(r"Invariant\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated", txt)
            vname = m.group(1) if m else ""
            return _fail_info("VIOLATION_INVARIANT", c, "violation frame %d (%s) at line %d observed before timeout" % (c, vname, fr["start_line"]), vname)
        if c == 2114:
            return _fail_info("DEADLOCK", c, "deadlock frame 2114 at line %d observed before timeout" % fr["start_line"], "DEADLOCK")
        if c == 2116:
            m = re.search(r"Temporal property\s+([A-Za-z_][A-Za-z0-9_]*)\s+was violated", txt)
            vname = m.group(1) if m else ""
            return _fail_info("VIOLATION_TEMPORAL", c, "temporal violation frame 2116 (%s) at line %d observed before timeout" % (vname, fr["start_line"]), vname)
        if c == 2112:
            m = re.search(r"Action property\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated", txt)
            vname = m.group(1) if m else ""
            return _fail_info("VIOLATION_TEMPORAL", c, "action violation frame 2112 (%s) at line %d observed before timeout" % (vname, fr["start_line"]), vname)
        if c in CFG_ERROR_CODES:
            return _fail_info("ILLEGAL_CFG", c, "cfg error frame %d at line %d observed before timeout" % (c, fr["start_line"]))
        if c == 3002:
            return _fail_info("SANY_ERROR", c, "SANY error frame 3002 at line %d observed before timeout" % fr["start_line"])

    for fr in frames:
        c = fr["code"]
        if fr["cls"] == 1:
            return _fail_info("TLC_ERROR", c, "error frame %d:%d at line %d observed before timeout" % (c, fr["cls"], fr["start_line"]))

    # 2) Any unclosed error/violation/warning/trace-header frame MUST also block TIMEOUT_BUDGET.
    for fr in stack:
        c = fr["code"]
        cls = fr["cls"]
        if _is_non_downgradable_header(c, cls):
            partial_txt = "\n".join(fr["lines"])
            m_inv = re.search(r"Invariant\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated", partial_txt)
            hint_sym = m_inv.group(1) if m_inv else ""
            rsn = "TLC_WARNING_REJECTED" if c in REJECTED_WARNINGS else "TLC_ERROR"
            detail = "unclosed error/violation frame %d:%d at line %d%s before timeout (non-downgradable)" % (
                c, cls, fr["start_line"], (" (%s)" % hint_sym) if hint_sym else ""
            )
            return _fail_info(rsn, c, detail, "")

    # 3) Post-search completion/finish frames (closed OR unclosed in stack) and ordering/class anomalies
    #    MUST NOT be downgraded to TIMEOUT_BUDGET.
    all_frames = list(frames) + list(stack)
    for fr in all_frames:
        c = fr["code"]
        if c in (2185, 2193, 2199, 2186) and fr["cls"] != 0:
            return _fail_info(
                "OUTPUT_TAMPER", c,
                "unexpected class %d for lifecycle/stats frame %d at line %d before timeout (non-downgradable)" % (fr["cls"], c, fr["start_line"]),
            )

    start_indices = [i for i, fr in enumerate(all_frames) if fr["code"] == 2185 and fr["cls"] == 0]
    success_indices = [i for i, fr in enumerate(all_frames) if fr["code"] == 2193 and fr["cls"] == 0]
    stats_indices = [i for i, fr in enumerate(all_frames) if fr["code"] == 2199 and fr["cls"] == 0]
    finished_indices = [i for i, fr in enumerate(all_frames) if fr["code"] == 2186 and fr["cls"] == 0]

    if len(start_indices) > 1 or len(success_indices) > 1 or len(stats_indices) > 1 or len(finished_indices) > 1:
        return _fail_info("OUTPUT_TAMPER", 2185, "duplicate lifecycle/stats frame observed before timeout (non-downgradable)")

    first_start = start_indices[0] if start_indices else -1
    first_finish_bound = min(
        success_indices + finished_indices + ([len(all_frames)] if not (success_indices or finished_indices) else [])
    )
    if success_indices or finished_indices or stats_indices:
        if (
            (success_indices and first_start >= 0 and success_indices[0] < first_start)
            or (stats_indices and first_start >= 0 and stats_indices[0] < first_start)
            or (finished_indices and first_start >= 0 and finished_indices[0] < first_start)
            or (success_indices and finished_indices and success_indices[0] > finished_indices[0])
            or (stats_indices and finished_indices and stats_indices[0] > finished_indices[0])
        ):
            return _fail_info("OUTPUT_TAMPER", 2193, "lifecycle/stats frame order anomaly observed before timeout (non-downgradable)")
        seen_codes = [c for c, idxs in ((2193, success_indices), (2199, stats_indices), (2186, finished_indices)) if idxs]
        has_unclosed_fin = any(fr["code"] in (2193, 2199, 2186) for fr in stack)
        return _fail_info(
            "TLC_FINISH_TIMEOUT", seen_codes[0],
            "TLC timed out during completion/finalization (%s frame(s) %s; non-downgradable)" % (
                "unclosed" if has_unclosed_fin else "closed", seen_codes
            ),
        )

    # Real in-flight search progress MUST be a closed frame strictly after 2185:0 and exclude final 2199 stats.
    closed_starts = [i for i, fr in enumerate(frames) if fr["code"] == 2185 and fr["cls"] == 0]
    has_start = bool(closed_starts)
    has_search_progress = has_start and any(
        i > closed_starts[0] and i < first_finish_bound and fr["code"] in (2269, 2190, 2200) and fr["cls"] == 0
        for i, fr in enumerate(frames)
    )
    return {"verdict": "NO_ERROR", "has_start": has_start, "has_search_progress": has_search_progress, "progress_hint": ph}


def evaluate_tlc_timeout_output(raw_text, mod_name="", emit_stderr=False):
    scan = scan_partial_tlc_violation(raw_text)
    if scan["verdict"] == "FAIL":
        return scan
    if not raw_text.strip():
        return {
            "verdict": "FAIL",
            "reason": "TLC_STARTUP_TIMEOUT",
            "detail": "TLC timed out with empty output (no search progress evidence; non-downgradable)",
            "progress_hint": "",
            "distinct": 0, "generated": 0, "depth": 0,
            "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0,
        }
    if not (scan.get("has_start") and scan.get("has_search_progress")):
        ph = scan.get("progress_hint", "")
        return {
            "verdict": "FAIL",
            "reason": "TLC_STARTUP_TIMEOUT",
            "detail": "TLC timed out before measurable search progress (has_start=%s has_search_progress=%s; non-downgradable)" % (
                scan.get("has_start"), scan.get("has_search_progress")
            ),
            "progress_hint": ph,
            "distinct": 0, "generated": 0, "depth": 0,
            "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0,
        }
    ph = scan.get("progress_hint", "")
    if emit_stderr and ph:
        print("TIMEOUT_PROGRESS %s: %s" % (mod_name, ph), file=sys.stderr)
    return {
        "verdict": "TIMEOUT",
        "reason": "TIMEOUT_BUDGET",
        "detail": ("progress_hint: " + ph) if ph else "",
        "progress_hint": ph,
        "distinct": 0,
        "generated": 0,
        "depth": 0,
        "violated_name": "",
        "has_2122": False,
        "has_2218": False,
        "state_frame_count": 0,
    }


def run_isolated_cmd(cmd, cwd, timeout_sec, run_dir):
    priv_home = os.path.join(run_dir, "priv_home")
    priv_tmp = os.path.join(run_dir, "priv_tmp")
    os.makedirs(priv_home, exist_ok=True)
    os.makedirs(priv_tmp, exist_ok=True)
    env = {"PATH": "/usr/bin:/bin", "HOME": priv_home, "TMPDIR": priv_tmp}
    full_cmd = [TIMEOUT_BIN, "--kill-after=5", str(timeout_sec)] + cmd
    t0 = time.monotonic()
    p = subprocess.Popen(
        full_cmd, cwd=cwd, env=env,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    ACTIVE_PROCS.append(p)
    chunks = []
    total = 0
    overflow = False
    try:
        while True:
            chunk = p.stdout.read(65536)
            if not chunk:
                break
            total += len(chunk)
            if total <= MAX_TLC_OUT_BYTES:
                chunks.append(chunk)
            else:
                overflow = True
                try:
                    os.killpg(os.getpgid(p.pid), signal.SIGKILL)
                except Exception:
                    p.kill()
                break
        rc = p.wait()
    finally:
        if p in ACTIVE_PROCS:
            ACTIVE_PROCS.remove(p)
    elapsed = time.monotonic() - t0
    out_text = b"".join(chunks).decode("utf-8", "replace")
    return rc, elapsed, overflow, out_text


def write_cfg_from_info(cfg_info, mutation_override=None, only_property=None, only_invariant=None, force_no_deadlock=False):
    lines = []
    if cfg_info["spec"] is not None:
        lines.append("SPECIFICATION " + cfg_info["spec"])
    else:
        lines.append("INIT " + cfg_info["init"])
        lines.append("NEXT " + cfg_info["next"])

    for k, v in cfg_info["constants"].items():
        if k == "Mutation" and mutation_override is not None:
            lines.append("CONSTANT %s = %s" % (k, mutation_override))
        else:
            lines.append("CONSTANT %s = %s" % (k, v))

    if only_invariant is not None:
        lines.append("INVARIANT " + only_invariant)
        lines.append("CHECK_DEADLOCK FALSE")
    elif only_property is not None:
        lines.append("PROPERTY " + only_property)
        if not cfg_info["deadlock_check"]:
            lines.append("CHECK_DEADLOCK FALSE")
    else:
        for inv in cfg_info["invariants"]:
            lines.append("INVARIANT " + inv)
        for prop in cfg_info["properties"]:
            lines.append("PROPERTY " + prop)
        if not cfg_info["deadlock_check"]:
            lines.append("CHECK_DEADLOCK FALSE")
    return "\n".join(lines) + "\n"


def verify_generated_cfg_safety(gen_cfg_text, parsed_tla_for_run, main_cfg, reach_op=None):
    err, msg, sub_cfg = parse_and_audit_cfg(gen_cfg_text, parsed_tla_for_run, allow_nodeadlock_inv=(reach_op is not None))
    if err:
        return (False, "generated cfg failed re-audit: %s (%s)" % (err, msg))
    if sub_cfg["spec"] != main_cfg["spec"] or sub_cfg["init"] != main_cfg["init"] or sub_cfg["next"] != main_cfg["next"]:
        return (False, "generated cfg spec/init/next drifted from main")
    for k, v in main_cfg["constants"].items():
        if k != "Mutation" and sub_cfg["constants"].get(k) != v:
            return (False, "generated cfg constant %s drifted from main" % k)
    if reach_op is not None:
        if sub_cfg["invariants"] != [reach_op] or sub_cfg["properties"] != []:
            return (False, "generated reach cfg targets invalid")
    else:
        if not (set(sub_cfg["invariants"]) <= set(main_cfg["invariants"])) or not (set(sub_cfg["properties"]) <= set(main_cfg["properties"])):
            return (False, "generated witness cfg targets not subset of main")
    return (True, "")


def evaluate_model(tla_path, timeout_sec, min_distinct, explore, target_idx=1):
    eval_t0 = time.monotonic()
    res_meta = {"workers": TLC_WORKERS, "max_heap": MAX_HEAP, "timeout_sec": timeout_sec}
    if os.path.islink(tla_path) or not os.path.isfile(tla_path):
        return {"usage_err": "missing or symlinked .tla: %s" % tla_path}
    src_dir = os.path.dirname(os.path.abspath(tla_path))
    fname = os.path.basename(tla_path)
    if not fname.endswith(".tla"):
        return {"usage_err": "target is not a .tla file: %s" % tla_path}
    mod_name = fname[:-4]
    if not MOD_NAME_RE.match(mod_name):
        return {"usage_err": "invalid module filename: %s" % fname}

    cfg_src = os.path.join(src_dir, mod_name + ".cfg")
    gate_src = os.path.join(src_dir, mod_name + ".gate")

    ev_model_dir = os.path.join(RUN_OUT_DIR, "%s-%02d" % (mod_name, target_idx))
    try:
        os.makedirs(ev_model_dir, exist_ok=False)
    except OSError as exc:
        return {"usage_err": "failed to create unique output directory %s: %s" % (ev_model_dir, exc)}

    run_counter = [0]
    runs_meta = []

    def build_timing(runs_list):
        sany_tot = sum(int(x.get("sany_ms", 0)) for x in runs_list)
        tlc_main = sum(int(x.get("tlc_ms", 0)) for x in runs_list if x.get("stage") == "tlc_main")
        tlc_sub = sum(int(x.get("tlc_ms", 0)) for x in runs_list if x.get("stage") in ("tlc_witness", "tlc_reach"))
        total_ms = int(round((time.monotonic() - eval_t0) * 1000))
        return {
            "sany_total_ms": sany_tot,
            "tlc_main_ms": tlc_main,
            "tlc_subruns_ms": tlc_sub,
            "total_ms": max(total_ms, sany_tot + tlc_main + tlc_sub),
        }

    bundle_sha = ""

    def make_res(
        verdict, reason, distinct=0, generated=0, depth=0, witness="NA", tw="0/0", uw="none",
        reach="NA", dl="on", tlc_rc=-1, detail="", runs=None, consts=None, progress_hint="",
        targets_declared=0, targets_declared_witnessed=0, targets_actually_caught=0,
        witness_caught_count=0, witness_total_count=0,
    ):
        rlist = runs if runs is not None else []
        return {
            "name": mod_name,
            "verdict": verdict,
            "reason": reason,
            "distinct": distinct,
            "generated": generated,
            "depth": depth,
            "witness": witness,
            "targets_witnessed": tw,
            "targets_declared": targets_declared,
            "targets_declared_witnessed": targets_declared_witnessed,
            "targets_actually_caught": targets_actually_caught,
            "witness_caught_count": witness_caught_count,
            "witness_total_count": witness_total_count,
            "unwitnessed": uw,
            "reach": reach,
            "deadlock_check": dl,
            "min_distinct": min_distinct,
            "tlc_rc": tlc_rc,
            "jre": JRE_STATUS,
            "sha256": bundle_sha,
            "detail": detail,
            "progress_hint": progress_hint,
            "out_dir": ev_model_dir,
            "resources": dict(res_meta),
            "timing_ms": build_timing(rlist),
            "constants": consts or {},
            "runs": rlist,
        }

    # Bounded regular-file validation before copying or reading any input content.
    tla_status, tla_bytes, tla_sz, tla_err = read_regular_file_bounded(tla_path, MAX_TLA_BYTES)
    if tla_status == "TOO_LARGE":
        return make_res("FAIL", "LINE_BUDGET", detail="tla %s" % tla_err)
    if tla_status != "OK":
        return {"usage_err": "invalid .tla (%s): %s" % (tla_status, tla_path)}

    has_cfg = False
    cfg_bytes = b""
    if os.path.lexists(cfg_src):
        cfg_status, cfg_bytes, cfg_sz, cfg_err = read_regular_file_bounded(cfg_src, MAX_CFG_BYTES)
        if cfg_status == "TOO_LARGE":
            return make_res("FAIL", "LINE_BUDGET", detail="cfg %s" % cfg_err)
        if cfg_status != "OK":
            return make_res("FAIL", "ILLEGAL_CFG", detail="invalid .cfg (%s): %s" % (cfg_status, cfg_err))
        has_cfg = True

    has_gate = False
    gate_bytes = b""
    if os.path.lexists(gate_src):
        gate_status, gate_bytes, gate_sz, gate_err = read_regular_file_bounded(gate_src, MAX_GATE_BYTES)
        if gate_status == "TOO_LARGE":
            return make_res("FAIL", "LINE_BUDGET", detail="gate %s" % gate_err)
        if gate_status != "OK":
            return make_res("FAIL", "ILLEGAL_WITNESS", detail="invalid .gate (%s): %s" % (gate_status, gate_err))
        has_gate = True

    iso_dir = os.path.join(WORK_TMP, "iso_" + mod_name + "_" + str(int(time.time() * 1e6)) + "_" + uuid.uuid4().hex[:6])
    try:
        os.makedirs(iso_dir, exist_ok=True)
        iso_tla = os.path.join(iso_dir, mod_name + ".tla")
        with open(iso_tla, "wb") as f:
            f.write(tla_bytes)
        if has_cfg:
            with open(os.path.join(iso_dir, mod_name + ".cfg"), "wb") as f:
                f.write(cfg_bytes)
        if has_gate:
            with open(os.path.join(iso_dir, mod_name + ".gate"), "wb") as f:
                f.write(gate_bytes)
    except OSError as exc:
        return {"usage_err": "failed to create model isolation workspace (%s): %s" % (iso_dir, exc)}

    h = hashlib.sha256()
    h.update(tla_bytes)
    h.update(b"\x00CFG\x00" + cfg_bytes)
    h.update(b"\x00GATE\x00" + gate_bytes)
    bundle_sha = h.hexdigest()

    # Step 1: Budget
    tla_lines = count_physical_lines(tla_bytes)
    if tla_lines > MAX_TLA_LINES or len(tla_bytes) > MAX_TLA_BYTES:
        return make_res("FAIL", "LINE_BUDGET", detail="tla lines=%d bytes=%d" % (tla_lines, len(tla_bytes)))
    for ln in tla_bytes.split(b"\n"):
        if len(ln) > MAX_TLA_LINE_BYTES:
            return make_res("FAIL", "LINE_BUDGET", detail="tla line > 300 bytes")
    if not has_cfg:
        return make_res("FAIL", "ILLEGAL_CFG", detail="missing .cfg")
    cfg_lines = count_physical_lines(cfg_bytes)
    if cfg_lines > MAX_CFG_LINES:
        return make_res("FAIL", "LINE_BUDGET", detail="cfg lines=%d" % cfg_lines)
    if has_gate:
        gate_lines = count_physical_lines(gate_bytes)
        if gate_lines > MAX_GATE_LINES:
            return make_res("FAIL", "LINE_BUDGET", detail="gate lines=%d" % gate_lines)

    # Step 2: Lex
    err, msg, code_only = lex_tla(tla_bytes)
    if err:
        return make_res("FAIL", err, detail=msg)
    err, msg, body, footer_offset = check_module_structure(code_only, mod_name)
    if err:
        return make_res("FAIL", err, detail=msg)

    # Step 3: Forbidden operators
    fop = check_forbidden_ops(body)
    if fop:
        return make_res("FAIL", fop[0], detail=fop[1])

    # Step 4: Module whitelist & declarations
    err, msg, parsed_tla = parse_tla_declarations_and_modules(body)
    if err:
        return make_res("FAIL", err, detail=msg)

    # Step 5: CFG audit
    try:
        cfg_text = cfg_bytes.decode("utf-8")
    except UnicodeDecodeError:
        return make_res("FAIL", "ILLEGAL_CFG", detail="non-UTF-8 cfg")
    err, msg, cfg_info = parse_and_audit_cfg(cfg_text, parsed_tla)
    if err:
        return make_res("FAIL", err, detail=msg)
    dl_str = "on" if cfg_info["deadlock_check"] else "off"
    n_declared_targets = len(cfg_info["invariants"]) + len(cfg_info["properties"])
    zero_tw = "0/%d" % n_declared_targets

    # Step 6 & 7: Targets & Fairness
    err, msg, spec_info = check_targets_and_fairness(parsed_tla, cfg_info)
    if err:
        return make_res("FAIL", err, tw=zero_tw, dl=dl_str, detail=msg, consts=cfg_info["constants"], targets_declared=n_declared_targets)

    # Step 8: Gate & Witness dependency
    gate_text = None
    if has_gate:
        try:
            gate_text = gate_bytes.decode("utf-8")
        except UnicodeDecodeError:
            return make_res("FAIL", "ILLEGAL_WITNESS", tw=zero_tw, dl=dl_str, detail="non-UTF-8 gate", consts=cfg_info["constants"], targets_declared=n_declared_targets)
    err, msg, gate_info = parse_and_audit_gate(gate_text, parsed_tla, cfg_info, spec_info, EXPLORE_MODE)
    if err:
        return make_res("FAIL", err, tw=zero_tw, dl=dl_str, detail=msg, consts=cfg_info["constants"], targets_declared=n_declared_targets)

    declared_witnessed_targets = set()
    for _, wtgt in gate_info["witnesses"]:
        if wtgt.startswith("INVARIANT:"):
            declared_witnessed_targets.add(wtgt[len("INVARIANT:"):])
        elif wtgt.startswith("PROPERTY:"):
            declared_witnessed_targets.add(wtgt[len("PROPERTY:"):])
    n_declared_witnessed = len(declared_witnessed_targets)
    uw_str = gate_info["unwitnessed_str"]
    w_total = len(gate_info["witnesses"])

    def exec_tlc_run(label, cfg_content, stage="tlc_main", tla_content=None, check_vacuous=True):
        run_counter[0] += 1
        rdir = os.path.join(ev_model_dir, "run-%02d-%s" % (run_counter[0], label))
        run_iso = os.path.join(iso_dir, "exec_%02d" % run_counter[0])
        meta_dir = os.path.join(run_iso, "meta")
        java_tmp = os.path.join(run_iso, "java_tmp")
        tla_f = os.path.join(run_iso, mod_name + ".tla")
        cfg_f = os.path.join(run_iso, mod_name + ".cfg")
        try:
            os.makedirs(rdir, exist_ok=True)
            os.makedirs(run_iso, exist_ok=True)
            os.makedirs(meta_dir, exist_ok=True)
            os.makedirs(java_tmp, exist_ok=True)
            with open(tla_f, "wb") as f:
                f.write(tla_content.encode("utf-8") if tla_content is not None else tla_bytes)
            with open(cfg_f, "w", encoding="utf-8") as f:
                f.write(cfg_content)
        except OSError as exc:
            return {"io_err": "failed to prepare run evidence/workspace for %s (%s): %s" % (label, rdir, exc)}

        sany_rc, sany_el, sany_ov, sany_out = run_isolated_cmd(
            [JAVA_BIN, "-Xmx" + MAX_HEAP, "-Djava.io.tmpdir=" + java_tmp, "-cp", JAR_PATH, "tla2sany.SANY", "-error-codes", mod_name + ".tla"],
            run_iso, SANY_TIMEOUT, run_iso,
        )
        sany_ms = int(round(sany_el * 1000))
        sany_log = os.path.join(rdir, "sany.out")
        try:
            with open(sany_log, "w", encoding="utf-8") as f:
                f.write(sany_out)
        except OSError as exc:
            return {"io_err": "failed to write SANY log %s: %s" % (sany_log, exc)}
        if sany_ov:
            sres = {"verdict": "FAIL", "reason": "TLC_ERROR", "stage": "sany", "timed_out": False, "completed": False, "rc": sany_rc, "out_path": sany_log, "detail": "SANY output overflow", "sany_ms": sany_ms, "tlc_ms": 0, "wall_ms": sany_ms}
            runs_meta.append({"label": label, "stage": "sany", "timed_out": False, "completed": False, "rc": sany_rc, "reason": "TLC_ERROR", "out_path": sany_log, "detail": sres["detail"], "sany_ms": sany_ms, "tlc_ms": 0, "wall_ms": sany_ms})
            return sres
        if sany_rc == 124 or (sany_rc == 137 and sany_el >= SANY_TIMEOUT):
            sres = {"verdict": "FAIL", "reason": "SANY_TIMEOUT", "stage": "sany", "timed_out": True, "completed": False, "rc": sany_rc, "out_path": sany_log, "detail": "SANY timed out after %ds" % SANY_TIMEOUT, "progress_hint": "SANY timed out", "sany_ms": sany_ms, "tlc_ms": 0, "wall_ms": sany_ms}
            runs_meta.append({"label": label, "stage": "sany", "timed_out": True, "completed": False, "rc": sany_rc, "reason": "SANY_TIMEOUT", "out_path": sany_log, "detail": sres["detail"], "sany_ms": sany_ms, "tlc_ms": 0, "wall_ms": sany_ms})
            return sres
        if sany_rc != 0:
            sres = {"verdict": "FAIL", "reason": "SANY_ERROR", "stage": "sany", "timed_out": False, "completed": False, "rc": sany_rc, "out_path": sany_log, "detail": "SANY failed rc=%d" % sany_rc, "sany_ms": sany_ms, "tlc_ms": 0, "wall_ms": sany_ms}
            runs_meta.append({"label": label, "stage": "sany", "timed_out": False, "completed": False, "rc": sany_rc, "reason": "SANY_ERROR", "out_path": sany_log, "detail": sres["detail"], "sany_ms": sany_ms, "tlc_ms": 0, "wall_ms": sany_ms})
            return sres

        tlc_rc, tlc_el, tlc_ov, tlc_out = run_isolated_cmd(
            [JAVA_BIN, "-Xmx" + MAX_HEAP, "-Djava.io.tmpdir=" + java_tmp, "-cp", JAR_PATH, "tlc2.TLC", "-tool", "-workers", str(TLC_WORKERS), "-cleanup", "-metadir", meta_dir, "-config", cfg_f, mod_name],
            run_iso, timeout_sec, run_iso,
        )
        tlc_ms = int(round(tlc_el * 1000))
        wall_ms = sany_ms + tlc_ms
        tlc_log = os.path.join(rdir, "tlc.out")
        try:
            with open(tlc_log, "w", encoding="utf-8") as f:
                f.write(tlc_out)
            with open(os.path.join(rdir, "rc.txt"), "w", encoding="utf-8") as f:
                f.write(str(tlc_rc) + "\n")
        except OSError as exc:
            return {"io_err": "failed to write TLC log %s: %s" % (tlc_log, exc)}

        timed_out = False
        completed = False
        if tlc_ov:
            parsed = {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "TLC output > 50MB", "distinct": 0, "generated": 0, "depth": 0, "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0}
        elif tlc_rc == 124 or (tlc_rc == 137 and tlc_el >= timeout_sec):
            timed_out = True
            parsed = evaluate_tlc_timeout_output(tlc_out, mod_name=mod_name, emit_stderr=True)
        elif tlc_rc == 137 or tlc_rc < 0:
            parsed = {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "external kill or signal rc=%d" % tlc_rc, "distinct": 0, "generated": 0, "depth": 0, "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0}
        else:
            parsed = parse_tlc_tool_output(tlc_out, tlc_rc, check_vacuous=check_vacuous)
            completed = (parsed.get("reason") != "OUTPUT_TAMPER")

        parsed["stage"] = stage
        parsed["timed_out"] = timed_out
        parsed["completed"] = completed
        parsed["rc"] = tlc_rc
        parsed["out_path"] = tlc_log
        parsed["sany_ms"] = sany_ms
        parsed["tlc_ms"] = tlc_ms
        parsed["wall_ms"] = wall_ms
        runs_meta.append({
            "label": label, "stage": stage, "timed_out": timed_out, "completed": completed,
            "rc": tlc_rc, "reason": parsed["reason"],
            "out_path": tlc_log, "detail": parsed.get("detail", ""),
            "sany_ms": sany_ms, "tlc_ms": tlc_ms, "wall_ms": wall_ms,
        })
        return parsed

    # Main run
    main_res = exec_tlc_run("main", cfg_text, stage="tlc_main")
    if "io_err" in main_res:
        return {"usage_err": main_res["io_err"]}
    if main_res["verdict"] != "PASS":
        return make_res(
            main_res["verdict"], main_res["reason"],
            distinct=main_res.get("distinct", 0),
            generated=main_res.get("generated", 0),
            depth=main_res.get("depth", 0),
            tw=zero_tw, uw=uw_str, dl=dl_str, tlc_rc=main_res["rc"],
            detail=main_res.get("detail", ""),
            progress_hint=main_res.get("progress_hint", ""),
            runs=runs_meta, consts=cfg_info["constants"],
            targets_declared=n_declared_targets,
            targets_declared_witnessed=n_declared_witnessed,
            targets_actually_caught=0,
            witness_caught_count=0,
            witness_total_count=w_total,
        )

    main_dist = main_res["distinct"]
    main_gen = main_res["generated"]
    main_depth = main_res["depth"]
    if main_dist < min_distinct:
        return make_res(
            "FAIL", "VACUOUS_STATES",
            distinct=main_dist, generated=main_gen, depth=main_depth,
            tw=zero_tw, uw=uw_str, dl=dl_str, tlc_rc=main_res["rc"],
            detail="distinct %d < min_distinct %d" % (main_dist, min_distinct),
            runs=runs_meta, consts=cfg_info["constants"],
            targets_declared=n_declared_targets,
            targets_declared_witnessed=n_declared_witnessed,
            targets_actually_caught=0,
            witness_caught_count=0,
            witness_total_count=w_total,
        )

    if EXPLORE_MODE:
        return make_res(
            "EXPLORED", "OK",
            distinct=main_dist, generated=main_gen, depth=main_depth,
            witness="NA", tw="NA" if gate_text is None else zero_tw, uw=uw_str, reach="NA", dl=dl_str, tlc_rc=main_res["rc"],
            runs=runs_meta, consts=cfg_info["constants"],
            targets_declared=n_declared_targets,
            targets_declared_witnessed=n_declared_witnessed,
            targets_actually_caught=0,
            witness_caught_count=0,
            witness_total_count=w_total,
        )

    # Witness runs with depth-of-defense cfg re-audit
    w_caught = 0
    actual_caught_targets = set()
    for idx, (mval, target) in enumerate(gate_info["witnesses"], 1):
        only_prop = target[len("PROPERTY:"):] if target.startswith("PROPERTY:") else None
        w_cfg = write_cfg_from_info(cfg_info, mutation_override=mval, only_property=only_prop)
        safe_ok, safe_msg = verify_generated_cfg_safety(w_cfg, parsed_tla, cfg_info)
        if not safe_ok:
            cur_tw = "%d/%d" % (len(actual_caught_targets), n_declared_targets)
            return make_res(
                "FAIL", "ILLEGAL_WITNESS",
                distinct=main_dist, generated=main_gen, depth=main_depth,
                witness="%d/%d CAUGHT" % (w_caught, w_total),
                tw=cur_tw, uw=uw_str, reach="NA", dl=dl_str, tlc_rc=-1,
                detail=safe_msg, runs=runs_meta, consts=cfg_info["constants"],
                targets_declared=n_declared_targets,
                targets_declared_witnessed=n_declared_witnessed,
                targets_actually_caught=len(actual_caught_targets),
                witness_caught_count=w_caught,
                witness_total_count=w_total,
            )

        w_res = exec_tlc_run("witness_%d" % idx, w_cfg, stage="tlc_witness", check_vacuous=False)
        if "io_err" in w_res:
            return {"usage_err": w_res["io_err"]}
        caught = False
        # B1: Any timed-out, incomplete, or protocol-tampered subrun MUST NEVER count as a caught witness.
        if (not w_res.get("completed", False)) or w_res.get("timed_out", False):
            caught = False
        elif target.startswith("INVARIANT:"):
            tname = target[len("INVARIANT:"):]
            caught = (w_res["reason"] == "VIOLATION_INVARIANT" and w_res.get("violated_name") == tname)
            if caught:
                actual_caught_targets.add(tname)
        elif target.startswith("PROPERTY:"):
            tname = target[len("PROPERTY:"):]
            caught = (
                w_res["reason"] == "VIOLATION_TEMPORAL"
                and w_res.get("violated_name") == tname
                and (w_res.get("has_2122") or w_res.get("has_2218"))
            )
            if caught:
                actual_caught_targets.add(tname)
        elif target == "DEADLOCK":
            caught = (
                cfg_info["deadlock_check"]
                and w_res["reason"] == "DEADLOCK"
                and w_res.get("state_frame_count", 0) >= 2
            )

        if not caught:
            cur_tw = "%d/%d" % (len(actual_caught_targets), n_declared_targets)
            sub_prefix = (
                "incomplete/timed out during %s (not counted): " % w_res.get("stage", "tlc_witness")
                if (w_res.get("timed_out", False) or not w_res.get("completed", False) or w_res["reason"] in ("TIMEOUT_BUDGET", "SANY_TIMEOUT"))
                else ""
            )
            return make_res(
                "FAIL", "WITNESS_NOT_CAUGHT",
                distinct=main_dist, generated=main_gen, depth=main_depth,
                witness="%d/%d CAUGHT" % (w_caught, w_total),
                tw=cur_tw, uw=uw_str, reach="NA", dl=dl_str, tlc_rc=w_res["rc"],
                detail="%switness %s %s got %s (%s, frames=%d)" % (
                    sub_prefix, mval, target, w_res["reason"], w_res.get("violated_name", ""), w_res.get("state_frame_count", 0)
                ),
                runs=runs_meta, consts=cfg_info["constants"],
                targets_declared=n_declared_targets,
                targets_declared_witnessed=n_declared_witnessed,
                targets_actually_caught=len(actual_caught_targets),
                witness_caught_count=w_caught,
                witness_total_count=w_total,
            )
        w_caught += 1

    final_tw = "%d/%d" % (len(actual_caught_targets), n_declared_targets)

    # Reach runs (collision-free temp operator name inserted right before real footer_offset)
    r_total = len(gate_info["reaches"])
    r_reached = 0
    if r_total == 0:
        reach_str = "NA"
    else:
        tla_str = tla_bytes.decode("utf-8")
        used_ids = set(parsed_tla["all_ids"])
        for idx, pred in enumerate(gate_info["reaches"], 1):
            suffix = 0
            while True:
                cand = "__TLA_GATE_NOT_REACH_%d_%s" % (idx, hashlib.sha256(("%d:%d:%s" % (idx, suffix, bundle_sha)).encode()).hexdigest()[:8])
                if cand not in used_ids:
                    op_name = cand
                    used_ids.add(cand)
                    break
                suffix += 1
            mod_tla = tla_str[:footer_offset] + ("\n%s == ~(%s)\n" % (op_name, pred)) + tla_str[footer_offset:]
            parsed_reach_tla = {
                "constants": parsed_tla["constants"],
                "variables": parsed_tla["variables"],
                "defs": dict(parsed_tla["defs"], **{op_name: {"arity": 0, "body": "~(%s)" % pred, "ids": set([pred])}}),
            }
            r_cfg = write_cfg_from_info(cfg_info, only_invariant=op_name, force_no_deadlock=True)
            safe_ok, safe_msg = verify_generated_cfg_safety(r_cfg, parsed_reach_tla, cfg_info, reach_op=op_name)
            if not safe_ok:
                return make_res(
                    "FAIL", "ILLEGAL_WITNESS",
                    distinct=main_dist, generated=main_gen, depth=main_depth,
                    witness="%d/%d CAUGHT" % (w_caught, w_total),
                    tw=final_tw, uw=uw_str, reach="%d/%d" % (r_reached, r_total), dl=dl_str, tlc_rc=-1,
                    detail=safe_msg, runs=runs_meta, consts=cfg_info["constants"],
                    targets_declared=n_declared_targets,
                    targets_declared_witnessed=n_declared_witnessed,
                    targets_actually_caught=len(actual_caught_targets),
                    witness_caught_count=w_caught,
                    witness_total_count=w_total,
                )
            r_res = exec_tlc_run("reach_%d_%s" % (idx, pred), r_cfg, stage="tlc_reach", tla_content=mod_tla, check_vacuous=False)
            if "io_err" in r_res:
                return {"usage_err": r_res["io_err"]}
            # B1: Any timed-out, incomplete, or protocol-tampered subrun MUST NEVER count as reached.
            if (
                (not r_res.get("completed", False))
                or r_res.get("timed_out", False)
                or r_res["reason"] != "VIOLATION_INVARIANT"
                or r_res.get("violated_name") != op_name
            ):
                sub_prefix = (
                    "incomplete/timed out during %s (not counted, not proven unreachable): " % r_res.get("stage", "tlc_reach")
                    if (r_res.get("timed_out", False) or not r_res.get("completed", False) or r_res["reason"] in ("TIMEOUT_BUDGET", "SANY_TIMEOUT"))
                    else ""
                )
                return make_res(
                    "FAIL", "UNREACHED_ANTECEDENT",
                    distinct=main_dist, generated=main_gen, depth=main_depth,
                    witness="%d/%d CAUGHT" % (w_caught, w_total),
                    tw=final_tw, uw=uw_str, reach="%d/%d" % (r_reached, r_total),
                    dl=dl_str, tlc_rc=r_res["rc"],
                    detail="%sREACH %s not reached (got %s)" % (sub_prefix, pred, r_res["reason"]),
                    runs=runs_meta, consts=cfg_info["constants"],
                    targets_declared=n_declared_targets,
                    targets_declared_witnessed=n_declared_witnessed,
                    targets_actually_caught=len(actual_caught_targets),
                    witness_caught_count=w_caught,
                    witness_total_count=w_total,
                )
            r_reached += 1
        reach_str = "%d/%d" % (r_reached, r_total)

    return make_res(
        "PASS", "OK",
        distinct=main_dist, generated=main_gen, depth=main_depth,
        witness="%d/%d CAUGHT" % (w_caught, w_total),
        tw=final_tw, uw=uw_str, reach=reach_str, dl=dl_str, tlc_rc=main_res["rc"],
        runs=runs_meta, consts=cfg_info["constants"],
        targets_declared=n_declared_targets,
        targets_declared_witnessed=n_declared_witnessed,
        targets_actually_caught=len(actual_caught_targets),
        witness_caught_count=w_caught,
        witness_total_count=w_total,
    )


def format_result_line(r):
    return (
        "RESULT %s %s reason=%s distinct=%d generated=%d depth=%d "
        "witness=%s targets_witnessed=%s unwitnessed=%s reach=%s "
        "deadlock_check=%s min_distinct=%d tlc_rc=%d jre=%s sha256=%s"
    ) % (
        r["name"], r["verdict"], r["reason"], r["distinct"], r["generated"], r["depth"],
        r["witness"], r["targets_witnessed"], r["unwitnessed"], r["reach"],
        r["deadlock_check"], r["min_distinct"], r["tlc_rc"], r["jre"], r["sha256"],
    )


def run_v11_internal_checks():
    """Run targeted v1.1 regression checks (overwrite isolation, bounded reads, stale JSON, SANY stage, timing/resources)."""
    checks = []

    def record(name, ok, detail=""):
        checks.append((name, ok, detail))
        print("SELFTEST_V11 %s match=%s%s" % (name, ok, (" detail=" + detail) if (not ok and detail) else ""))

    tmp_root = os.path.join(WORK_TMP, "v11_checks_" + uuid.uuid4().hex[:6])
    os.makedirs(tmp_root, exist_ok=True)
    saved_explore = globals()["EXPLORE_MODE"]
    globals()["EXPLORE_MODE"] = False

    # 1) Same-name models and repeated runs produce unique non-overwriting evidence dirs & paths.
    try:
        d1 = os.path.join(tmp_root, "dup1")
        d2 = os.path.join(tmp_root, "dup2")
        os.makedirs(d1, exist_ok=True)
        os.makedirs(d2, exist_ok=True)
        simple_tla = (
            "---- MODULE DupM ----\n"
            "EXTENDS Naturals\n"
            "CONSTANT Mutation\n"
            "VARIABLE x\n"
            "Init == x = 0\n"
            "Next == x' = IF Mutation = \"M1\" THEN 5 ELSE IF x < 1 THEN x + 1 ELSE x\n"
            "Inv == x <= 1\n"
            "R1 == x = 1\n"
            "====\n"
        )
        simple_cfg = 'CONSTANT Mutation = "None"\nINIT Init\nNEXT Next\nINVARIANT Inv\n'
        simple_gate = 'WITNESS "M1" INVARIANT:Inv\nREACH R1\n'
        for dd in (d1, d2):
            with open(os.path.join(dd, "DupM.tla"), "w", encoding="utf-8") as f:
                f.write(simple_tla)
            with open(os.path.join(dd, "DupM.cfg"), "w", encoding="utf-8") as f:
                f.write(simple_cfg)
            with open(os.path.join(dd, "DupM.gate"), "w", encoding="utf-8") as f:
                f.write(simple_gate)

        r1 = evaluate_model(os.path.join(d1, "DupM.tla"), 30, 2, False, target_idx=1)
        r2 = evaluate_model(os.path.join(d2, "DupM.tla"), 30, 2, False, target_idx=2)
        p1 = set(x["out_path"] for x in r1["runs"])
        p2 = set(x["out_path"] for x in r2["runs"])
        ok_dup = (
            r1["verdict"] == "PASS" and r2["verdict"] == "PASS"
            and r1["out_dir"] != r2["out_dir"]
            and len(p1 & p2) == 0
            and all(os.path.isfile(p) for p in (p1 | p2))
        )
        record("non_overwrite_same_name", ok_dup, "dirs=%s,%s" % (r1.get("out_dir"), r2.get("out_dir")))

        # Verify timing_ms, resources, stage, and target counts on passing run.
        tm = r1.get("timing_ms", {})
        res_m = r1.get("resources", {})
        stages_ok = all(
            x.get("stage") in ("sany", "tlc_main", "tlc_witness", "tlc_reach")
            and isinstance(x.get("sany_ms"), int) and x["sany_ms"] >= 0
            and isinstance(x.get("tlc_ms"), int) and x["tlc_ms"] >= 0
            and isinstance(x.get("wall_ms"), int) and x["wall_ms"] >= 0
            for x in r1["runs"]
        )
        ok_meta = (
            res_m == {"workers": 1, "max_heap": "2g", "timeout_sec": 30}
            and all(isinstance(tm.get(k), int) and tm[k] >= 0 for k in ("sany_total_ms", "tlc_main_ms", "tlc_subruns_ms", "total_ms"))
            and stages_ok
            and r1["targets_declared"] == 1
            and r1["targets_declared_witnessed"] == 1
            and r1["targets_actually_caught"] == 1
            and r1["targets_witnessed"] == "1/1"
        )
        record("timing_resources_and_stage_schema", ok_meta, "timing=%s res=%s" % (tm, res_m))
    except Exception as exc:
        record("non_overwrite_same_name", False, str(exc))
        record("timing_resources_and_stage_schema", False, str(exc))

    # 2) Oversized .tla/.cfg/.gate & symlinks rejected before reading/copying.
    try:
        bd = os.path.join(tmp_root, "bounds")
        os.makedirs(bd, exist_ok=True)
        # Oversized .tla
        big_tla = os.path.join(bd, "BigTla.tla")
        with open(big_tla, "wb") as f:
            f.write(b"x" * (MAX_TLA_BYTES + 1))
        rb1 = evaluate_model(big_tla, 30, 2, False, target_idx=1)

        # Oversized .cfg
        with open(os.path.join(bd, "BigCfg.tla"), "w", encoding="utf-8") as f:
            f.write("---- MODULE BigCfg ----\nVARIABLE x\nInit == x = 0\nNext == x' = x\nInv == x = 0\n====\n")
        with open(os.path.join(bd, "BigCfg.cfg"), "wb") as f:
            f.write(b" " * (MAX_CFG_BYTES + 1))
        rb2 = evaluate_model(os.path.join(bd, "BigCfg.tla"), 30, 2, False, target_idx=2)

        # Oversized .gate
        with open(os.path.join(bd, "BigGate.tla"), "w", encoding="utf-8") as f:
            f.write("---- MODULE BigGate ----\nVARIABLE x\nInit == x = 0\nNext == x' = x\nInv == x = 0\n====\n")
        with open(os.path.join(bd, "BigGate.cfg"), "w", encoding="utf-8") as f:
            f.write("INIT Init\nNEXT Next\nINVARIANT Inv\n")
        with open(os.path.join(bd, "BigGate.gate"), "wb") as f:
            f.write(b"#" * (MAX_GATE_BYTES + 1))
        rb3 = evaluate_model(os.path.join(bd, "BigGate.tla"), 30, 2, False, target_idx=3)

        # Symlinked .cfg and .gate
        with open(os.path.join(bd, "SymCfg.tla"), "w", encoding="utf-8") as f:
            f.write("---- MODULE SymCfg ----\nVARIABLE x\nInit == x = 0\nNext == x' = x\nInv == x = 0\n====\n")
        real_cfg = os.path.join(bd, "real.cfg")
        with open(real_cfg, "w", encoding="utf-8") as f:
            f.write("INIT Init\nNEXT Next\nINVARIANT Inv\n")
        os.symlink(real_cfg, os.path.join(bd, "SymCfg.cfg"))
        rb4 = evaluate_model(os.path.join(bd, "SymCfg.tla"), 30, 2, False, target_idx=4)

        with open(os.path.join(bd, "SymGate.tla"), "w", encoding="utf-8") as f:
            f.write("---- MODULE SymGate ----\nVARIABLE x\nInit == x = 0\nNext == x' = x\nInv == x = 0\n====\n")
        with open(os.path.join(bd, "SymGate.cfg"), "w", encoding="utf-8") as f:
            f.write("INIT Init\nNEXT Next\nINVARIANT Inv\n")
        real_gate = os.path.join(bd, "real.gate")
        with open(real_gate, "w", encoding="utf-8") as f:
            f.write("# ok\n")
        os.symlink(real_gate, os.path.join(bd, "SymGate.gate"))
        rb5 = evaluate_model(os.path.join(bd, "SymGate.tla"), 30, 2, False, target_idx=5)

        ok_bounds = (
            rb1["reason"] == "LINE_BUDGET"
            and rb2["reason"] == "LINE_BUDGET"
            and rb3["reason"] == "LINE_BUDGET"
            and rb4["reason"] == "ILLEGAL_CFG"
            and rb5["reason"] == "ILLEGAL_WITNESS"
        )
        record("bounded_input_and_symlink_reject", ok_bounds, "got=%s" % [rb1["reason"], rb2["reason"], rb3["reason"], rb4["reason"], rb5["reason"]])
    except Exception as exc:
        record("bounded_input_and_symlink_reject", False, str(exc))

    # 3) Main failure must report targets_witnessed=0/N (not static declared count) and SANY failure records runs[*].stage=sany.
    try:
        sd = os.path.join(tmp_root, "sany_stage")
        os.makedirs(sd, exist_ok=True)
        with open(os.path.join(sd, "BadSany.tla"), "w", encoding="utf-8") as f:
            f.write(
                "---- MODULE BadSany ----\n"
                "CONSTANT Mutation\n"
                "VARIABLE x\n"
                "Init == x = undefined_sym\n"
                "Next == x' = IF Mutation = \"M1\" THEN 1 ELSE 0\n"
                "Inv == x = 0\n"
                "====\n"
            )
        with open(os.path.join(sd, "BadSany.cfg"), "w", encoding="utf-8") as f:
            f.write('CONSTANT Mutation = "None"\nINIT Init\nNEXT Next\nINVARIANT Inv\n')
        with open(os.path.join(sd, "BadSany.gate"), "w", encoding="utf-8") as f:
            f.write('WITNESS "M1" INVARIANT:Inv\n')
        rs = evaluate_model(os.path.join(sd, "BadSany.tla"), 30, 2, False, target_idx=1)
        ok_sany = (
            rs["verdict"] == "FAIL"
            and rs["reason"] == "SANY_ERROR"
            and rs["targets_declared"] == 1
            and rs["targets_declared_witnessed"] == 1
            and rs["targets_actually_caught"] == 0
            and rs["targets_witnessed"] == "0/1"
            and len(rs["runs"]) == 1
            and rs["runs"][0]["stage"] == "sany"
            and rs["runs"][0]["reason"] == "SANY_ERROR"
        )
        record("sany_failure_stage_and_honest_witness_count", ok_sany, "res=%s" % rs.get("runs"))
    except Exception as exc:
        record("sany_failure_stage_and_honest_witness_count", False, str(exc))

    # 4) B3: Stale JSON handling, unrelated-file protection, collision rejection, empty --json, --out-dir regular file, readonly dir.
    try:
        # 4a) First succeed to own JSON, then fail (rc=2 missing target) -> same --json updated with error payload (no stale PASS!)
        owned_json = os.path.join(tmp_root, "owned_out.json")
        sub_out_dir = os.path.join(tmp_root, "sub_ev")
        dup_tla = os.path.join(tmp_root, "dup1", "DupM.tla")
        cp_ok = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", owned_json, "--out-dir", sub_out_dir, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        cp_fail = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", owned_json, "--out-dir", sub_out_dir, os.path.join(tmp_root, "nonexistent.tla")],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        updated_err = json.load(open(owned_json, "r", encoding="utf-8"))
        ok_sf = (cp_ok.returncode == 0 and cp_fail.returncode == 2 and updated_err.get("status") == "error" and updated_err.get("rc") == 2)
        record("b3_success_then_fail_no_stale_pass", ok_sf, "rc=%d,%d payload=%s" % (cp_ok.returncode, cp_fail.returncode, updated_err))

        # 4b) Refuse to delete or overwrite unrelated pre-existing file
        unrelated = os.path.join(tmp_root, "unrelated.txt")
        with open(unrelated, "w", encoding="utf-8") as f:
            f.write("KEEP_ME\n")
        cp_unrel = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", unrelated, "--out-dir", sub_out_dir, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        ok_unrel = (cp_unrel.returncode == 2 and os.path.isfile(unrelated) and open(unrelated, encoding="utf-8").read() == "KEEP_ME\n")
        record("b3_refuse_unrelated_existing_file", ok_unrel, "rc=%d" % cp_unrel.returncode)

        # 4c) Refuse --json colliding with input .tla
        cp_col = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", dup_tla, "--out-dir", sub_out_dir, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        ok_col = (cp_col.returncode == 2 and os.path.isfile(dup_tla) and "MODULE DupM" in open(dup_tla, encoding="utf-8").read())
        record("b3_refuse_json_input_collision", ok_col, "rc=%d" % cp_col.returncode)

        # 4d) Explicit empty --json "" and --out-dir as regular file -> rc=2
        cp_empty = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", "", "--version"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        reg_out = os.path.join(tmp_root, "reg_file_out")
        with open(reg_out, "w", encoding="utf-8") as f:
            f.write("x")
        cp_outreg = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--out-dir", reg_out, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        # 4e) Readonly parent directory for --json -> rc=2 with stale warning (best effort; root bypasses chmod)
        ro_dir = os.path.join(tmp_root, "ro_dir")
        os.makedirs(ro_dir, exist_ok=True)
        ro_json = os.path.join(ro_dir, "out.json")
        os.chmod(ro_dir, 0o555)
        try:
            cp_ro = subprocess.run(
                ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", ro_json, "--out-dir", sub_out_dir, dup_tla],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
            )
            ok_ro = (os.geteuid() == 0) or (cp_ro.returncode == 2 and "not writable" in cp_ro.stderr)
        finally:
            os.chmod(ro_dir, 0o755)
        ok_misc = (cp_empty.returncode == 2 and cp_outreg.returncode == 2 and ok_ro)
        record("b3_empty_json_outdir_file_and_readonly", ok_misc, "empty=%d outreg=%d ro=%s" % (cp_empty.returncode, cp_outreg.returncode, cp_ro.returncode))
    except Exception as exc:
        record("b3_success_then_fail_no_stale_pass", False, str(exc))
        record("b3_refuse_unrelated_existing_file", False, str(exc))
        record("b3_refuse_json_input_collision", False, str(exc))
        record("b3_empty_json_outdir_file_and_readonly", False, str(exc))

    # 5) Repeated CLI invocation against same --out-dir preserves both run subdirectories.
    try:
        rep_out_dir = os.path.join(tmp_root, "rep_ev")
        rep_json1 = os.path.join(tmp_root, "rep1.json")
        rep_json2 = os.path.join(tmp_root, "rep2.json")
        dup_tla = os.path.join(tmp_root, "dup1", "DupM.tla")
        cp1 = subprocess.run(["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", rep_json1, "--out-dir", rep_out_dir, dup_tla], stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
        cp2 = subprocess.run(["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", rep_json2, "--out-dir", rep_out_dir, dup_tla], stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
        j1 = json.load(open(rep_json1, "r", encoding="utf-8"))
        j2 = json.load(open(rep_json2, "r", encoding="utf-8"))
        ok_rep = (
            cp1.returncode == 0 and cp2.returncode == 0
            and j1["out_dir"] != j2["out_dir"]
            and j1["results"][0]["out_dir"] != j2["results"][0]["out_dir"]
            and os.path.isdir(j1["results"][0]["out_dir"])
            and os.path.isdir(j2["results"][0]["out_dir"])
        )
        record("rerun_non_overwrite_cli", ok_rep, "rc=%d,%d" % (cp1.returncode, cp2.returncode))
    except Exception as exc:
        record("rerun_non_overwrite_cli", False, str(exc))

    # 6) Simulated SANY timeout (rc=124) yields SANY_TIMEOUT (FAIL), never TIMEOUT_BUDGET.
    try:
        sd2 = os.path.join(tmp_root, "sany_timeout_sim")
        os.makedirs(sd2, exist_ok=True)
        with open(os.path.join(sd2, "StMock.tla"), "w", encoding="utf-8") as f:
            f.write(
                "---- MODULE StMock ----\n"
                "CONSTANT Mutation\n"
                "VARIABLE x\n"
                "Init == x = 0\n"
                "Next == x' = IF Mutation = \"M1\" THEN 1 ELSE 0\n"
                "Inv == x = 0\n"
                "====\n"
            )
        with open(os.path.join(sd2, "StMock.cfg"), "w", encoding="utf-8") as f:
            f.write('CONSTANT Mutation = "None"\nINIT Init\nNEXT Next\nINVARIANT Inv\n')
        with open(os.path.join(sd2, "StMock.gate"), "w", encoding="utf-8") as f:
            f.write('WITNESS "M1" INVARIANT:Inv\n')
        orig_run = globals()["run_isolated_cmd"]
        def _mock_sany_timeout(cmd, cwd, timeout_sec, run_dir):
            if "tla2sany.SANY" in cmd:
                return (124, float(SANY_TIMEOUT), False, "mock sany timeout")
            return orig_run(cmd, cwd, timeout_sec, run_dir)
        globals()["run_isolated_cmd"] = _mock_sany_timeout
        try:
            rst = evaluate_model(os.path.join(sd2, "StMock.tla"), 30, 2, False, target_idx=1)
        finally:
            globals()["run_isolated_cmd"] = orig_run
        ok_st = (
            rst["verdict"] == "FAIL"
            and rst["reason"] == "SANY_TIMEOUT"
            and len(rst["runs"]) == 1
            and rst["runs"][0]["stage"] == "sany"
            and rst["runs"][0]["reason"] == "SANY_TIMEOUT"
        )
        record("sany_timeout_graded_fail_not_rc3", ok_st, "got=%s runs=%s" % (rst["reason"], rst["runs"]))

        # 7) Simulated TLC timeout after emitting a violation frame yields FAIL (not TIMEOUT_BUDGET).
        viol_after_timeout = (
            "@!@!@STARTMSG 2262:0 @!@!@\nTLC2 Version 2026.12.16.022133 (rev: 7c00e6c)\n@!@!@ENDMSG 2262 @!@!@\n"
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting... (2026-12-22 01:00:00)\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2110:1 @!@!@\nInvariant Inv is violated.\n@!@!@ENDMSG 2110 @!@!@\n"
            "@!@!@STARTMSG 2217:4 @!@!@\n1: <Initial predicate>\n"
        )
        def _mock_tlc_timeout_viol(cmd, cwd, timeout_sec, run_dir):
            if "tlc2.TLC" in cmd:
                return (124, float(timeout_sec), False, viol_after_timeout)
            return orig_run(cmd, cwd, timeout_sec, run_dir)
        globals()["run_isolated_cmd"] = _mock_tlc_timeout_viol
        try:
            rtv = evaluate_model(os.path.join(sd2, "StMock.tla"), 30, 2, False, target_idx=2)
        finally:
            globals()["run_isolated_cmd"] = orig_run
        ok_tv = (
            rtv["verdict"] == "FAIL"
            and rtv["reason"] == "VIOLATION_INVARIANT"
            and len(rtv["runs"]) == 1
            and rtv["runs"][0]["stage"] == "tlc_main"
            and rtv["runs"][0]["timed_out"] is True
            and rtv["runs"][0]["completed"] is False
        )
        record("tlc_timeout_with_violation_graded_fail", ok_tv, "got=%s runs=%s" % (rtv["reason"], rtv["runs"]))

        # 8) B1: WITNESS & REACH subruns timing out (with closed 2110 frame, empty rc=124, deadline rc=137) MUST FAIL and NEVER count!
        sub_tla = os.path.join(sd2, "SubTo.tla")
        with open(sub_tla, "w", encoding="utf-8") as f:
            f.write(
                "---- MODULE SubTo ----\n"
                "EXTENDS Naturals\n"
                "CONSTANT Mutation\n"
                "VARIABLE x\n"
                "Init == x = 0\n"
                "Next == x' = IF Mutation = \"M1\" THEN 5 ELSE IF x < 1 THEN x + 1 ELSE x\n"
                "Inv == x <= 1\n"
                "R1 == x = 1\n"
                "====\n"
            )
        with open(os.path.join(sd2, "SubTo.cfg"), "w", encoding="utf-8") as f:
            f.write('CONSTANT Mutation = "None"\nINIT Init\nNEXT Next\nINVARIANT Inv\n')
        with open(os.path.join(sd2, "SubTo.gate"), "w", encoding="utf-8") as f:
            f.write('WITNESS "M1" INVARIANT:Inv\nREACH R1\n')
        base_ok = evaluate_model(sub_tla, 30, 2, False, target_idx=3)
        base_logs = [open(r["out_path"], encoding="utf-8").read() for r in base_ok["runs"]]
        w_closed_2110 = base_logs[1][:base_logs[1].index("@!@!@ENDMSG 2110 @!@!@") + len("@!@!@ENDMSG 2110 @!@!@")] + "\n"
        r_closed_2110 = base_logs[2][:base_logs[2].index("@!@!@ENDMSG 2110 @!@!@") + len("@!@!@ENDMSG 2110 @!@!@")] + "\n"

        def _run_sub_case(target_slot, fake_rc, fake_out, t_idx):
            cnt = [0]
            def _mock(cmd, cwd, timeout_sec, run_dir):
                if "tla2sany.SANY" in cmd:
                    return (0, 0.05, False, "SANY ok")
                k = cnt[0]
                cnt[0] += 1
                if k == target_slot:
                    return (fake_rc, float(timeout_sec), False, fake_out)
                return (0 if k == 0 else 12, 0.05, False, base_logs[k])
            globals()["run_isolated_cmd"] = _mock
            try:
                return evaluate_model(sub_tla, 30, 2, False, target_idx=t_idx)
            finally:
                globals()["run_isolated_cmd"] = orig_run

        w_to_2110 = _run_sub_case(1, 124, w_closed_2110, 4)
        w_to_empty = _run_sub_case(1, 124, "", 5)
        w_to_137 = _run_sub_case(1, 137, w_closed_2110, 6)
        r_to_2110 = _run_sub_case(2, 124, r_closed_2110, 7)
        r_to_empty = _run_sub_case(2, 124, "", 8)
        r_to_137 = _run_sub_case(2, 137, r_closed_2110, 9)
        ok_b1 = (
            base_ok["verdict"] == "PASS"
            and all(x["verdict"] == "FAIL" and x["reason"] == "WITNESS_NOT_CAUGHT" and x["witness_caught_count"] == 0 and x["targets_actually_caught"] == 0 for x in (w_to_2110, w_to_empty, w_to_137))
            and all(x["verdict"] == "FAIL" and x["reason"] == "UNREACHED_ANTECEDENT" and x["reach"] == "0/1" for x in (r_to_2110, r_to_empty, r_to_137))
        )
        record("b1_subrun_timeouts_never_count_or_pass", ok_b1, "w=%s r=%s" % ([(x["verdict"], x["reason"], x["witness_caught_count"]) for x in (w_to_2110, w_to_empty, w_to_137)], [(x["verdict"], x["reason"], x["reach"]) for x in (r_to_2110, r_to_empty, r_to_137)]))

        # 9) M4: exact 16384 B accepted boundary, .tla symlink rejected, and simulated inode identity change.
        exact_dir = os.path.join(tmp_root, "m4_bounds")
        os.makedirs(exact_dir, exist_ok=True)
        exact_base = "---- MODULE Exact16 ----\nVARIABLE x\nInit == x = 0\nNext == x' = x\nInv == x = 0\n====\n"
        pad_len = MAX_TLA_BYTES - len(exact_base.encode("utf-8"))
        # Pad with multiple <= 200B comment lines to stay within MAX_TLA_LINE_BYTES and MAX_TLA_LINES.
        chunks = []
        rem = pad_len
        while rem > 0:
            line_cap = min(rem, 180)
            if line_cap <= 4:
                chunks.append(" " * line_cap)
                rem -= line_cap
            else:
                chunks.append("(*" + ("a" * (line_cap - 5)) + "*)\n")
                rem -= line_cap
        exact_bytes = ("".join(chunks) + exact_base).encode("utf-8")
        exact_p = os.path.join(exact_dir, "Exact16.tla")
        with open(exact_p, "wb") as f:
            f.write(exact_bytes)
        st_ex, data_ex, sz_ex, _ = read_regular_file_bounded(exact_p, MAX_TLA_BYTES)
        sym_tla = os.path.join(exact_dir, "SymTla.tla")
        os.symlink(exact_p, sym_tla)
        st_sym, _, _, _ = read_regular_file_bounded(sym_tla, MAX_TLA_BYTES)
        fifo_p = os.path.join(exact_dir, "fifo.tla")
        os.mkfifo(fifo_p)
        st_fifo, _, _, _ = read_regular_file_bounded(fifo_p, MAX_TLA_BYTES)
        # Simulated (st_dev, st_ino) identity change between lstat and fstat.
        orig_fstat = os.fstat
        def _fake_fstat(fd):
            real_st = orig_fstat(fd)
            class _FakeStat(object):
                st_mode = real_st.st_mode
                st_dev = real_st.st_dev
                st_ino = real_st.st_ino + 1
                st_size = real_st.st_size
            return _FakeStat()
        os.fstat = _fake_fstat
        try:
            st_idchg, _, _, _ = read_regular_file_bounded(exact_p, MAX_TLA_BYTES)
        finally:
            os.fstat = orig_fstat
        ok_m4 = (len(exact_bytes) == MAX_TLA_BYTES and st_ex == "OK" and sz_ex == MAX_TLA_BYTES and st_sym == "SYMLINK" and st_fifo == "NOT_REGULAR" and st_idchg == "IDENTITY_CHANGED")
        record("m4_exact_cap_symlink_and_fifo", ok_m4, "len=%d ex=%s sym=%s fifo=%s idchg=%s" % (len(exact_bytes), st_ex, st_sym, st_fifo, st_idchg))

        # 10) B2 Round 3: LeaseLock main cuts containing 2193 / 2199 / 2186 x (rc=124, 137) -> all FAIL / TLC_FINISH_TIMEOUT.
        lease_tla_p = os.path.join(SKILL_ROOT, "examples/lease_lock/LeaseLock.tla")
        l_ok = evaluate_model(lease_tla_p, 30, 2, False, target_idx=10)
        l_main_log = open(l_ok["runs"][0]["out_path"], encoding="utf-8").read()
        cuts = []
        for marker in ("@!@!@ENDMSG 2193 @!@!@", "@!@!@ENDMSG 2199 @!@!@", "@!@!@ENDMSG 2186 @!@!@"):
            pos = l_main_log.index(marker) + len(marker)
            cuts.append((marker, l_main_log[:pos] + "\n"))
        b2_r3_ok = True
        b2_r3_bad = []
        for idx_c, (marker, cut_txt) in enumerate(cuts):
            for frc in (124, 137):
                def _mock_fin_to(cmd, cwd, timeout_sec, run_dir):
                    if "tla2sany.SANY" in cmd:
                        return (0, 0.05, False, "SANY ok")
                    return (frc, float(timeout_sec), False, cut_txt)
                globals()["run_isolated_cmd"] = _mock_fin_to
                try:
                    rf = evaluate_model(lease_tla_p, 30, 2, False, target_idx=20 + idx_c * 2 + (0 if frc == 124 else 1))
                finally:
                    globals()["run_isolated_cmd"] = orig_run
                if not (rf["verdict"] == "FAIL" and rf["reason"] == "TLC_FINISH_TIMEOUT"):
                    b2_r3_ok = False
                    b2_r3_bad.append((marker, frc, rf["verdict"], rf["reason"]))
        # Also verify genuine search progress (2269 / 2200) still yields TIMEOUT_BUDGET.
        gen_2269 = (
            "@!@!@STARTMSG 2262:0 @!@!@\nTLC2\n@!@!@ENDMSG 2262 @!@!@\n"
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2269:0 @!@!@\nComputed 256 initial states...\n@!@!@ENDMSG 2269 @!@!@\n"
        )
        p_gen = evaluate_tlc_timeout_output(gen_2269, emit_stderr=False)
        if not (p_gen["verdict"] == "TIMEOUT" and p_gen["reason"] == "TIMEOUT_BUDGET"):
            b2_r3_ok = False
            b2_r3_bad.append(("2269_ctrl", 124, p_gen["verdict"], p_gen["reason"]))
        record("b2_r3_finish_frames_timeout_not_rc3", b2_r3_ok, "bad=%s" % b2_r3_bad)

        # 11) B3 Round 3: refuse overwriting historical authoritative <run_out_dir>/check_tla.json.
        auth_ev_dir = os.path.join(tmp_root, "b3_r3_auth_ev")
        fixed_copy = os.path.join(tmp_root, "b3_r3_fixed.json")
        cp_auth1 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", fixed_copy, "--out-dir", auth_ev_dir, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        j_auth1 = json.load(open(fixed_copy, "r", encoding="utf-8"))
        auth_file = j_auth1["authoritative_json"]
        auth_sha_before = hashlib.sha256(open(auth_file, "rb").read()).hexdigest()
        cp_auth2 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", auth_file, "--out-dir", auth_ev_dir, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        auth_sha_after = hashlib.sha256(open(auth_file, "rb").read()).hexdigest()
        ok_auth_prot = (cp_auth1.returncode == 0 and cp_auth2.returncode == 2 and auth_sha_before == auth_sha_after)
        record("b3_r3_protect_historical_authoritative_json", ok_auth_prot, "rc1=%d rc2=%d same_sha=%s" % (cp_auth1.returncode, cp_auth2.returncode, auth_sha_before == auth_sha_after))

        # 12) B3 Round 3: PermissionError while creating run-01-main converges to rc=2 and updates fixed JSON.
        perm_json = os.path.join(tmp_root, "b3_r3_perm_fixed.json")
        perm_ev = os.path.join(tmp_root, "b3_r3_perm_ev")
        cp_p1 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", perm_json, "--out-dir", perm_ev, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        perm_auth = json.load(open(perm_json, "r", encoding="utf-8"))["authoritative_json"]
        perm_auth_sha_before = hashlib.sha256(open(perm_auth, "rb").read()).hexdigest()
        # Trigger PermissionError inside evaluate_model's exec_tlc_run by mocking os.makedirs for run-01-main.
        orig_makedirs = os.makedirs
        def _deny_run01(path, mode=0o777, exist_ok=False):
            if os.path.basename(path).startswith("run-01-"):
                raise PermissionError(13, "Permission denied", path)
            return orig_makedirs(path, mode=mode, exist_ok=exist_ok)
        os.makedirs = _deny_run01
        try:
            r_perm = evaluate_model(dup_tla, 30, 2, False, target_idx=30)
        finally:
            os.makedirs = orig_makedirs
        perm_auth_sha_after = hashlib.sha256(open(perm_auth, "rb").read()).hexdigest()
        ok_perm = (
            cp_p1.returncode == 0
            and isinstance(r_perm, dict) and "usage_err" in r_perm
            and "run-01-" in r_perm["usage_err"]
            and perm_auth_sha_before == perm_auth_sha_after
        )
        record("b3_r3_subrun_permission_error_converges_rc2", ok_perm, "r_perm=%s" % r_perm)

        # 13) B3 Round 3: missing toolchain/TLA_HOME early exit warns that --json is NOT from this run and preserves file.
        tc_json = os.path.join(tmp_root, "b3_r3_tc_fixed.json")
        tc_ev = os.path.join(tmp_root, "b3_r3_tc_ev")
        cp_tc1 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", tc_json, "--out-dir", tc_ev, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        tc_auth = json.load(open(tc_json, "r", encoding="utf-8"))["authoritative_json"]
        tc_auth_sha_before = hashlib.sha256(open(tc_auth, "rb").read()).hexdigest()
        bad_env = dict(os.environ)
        bad_env["TLA_HOME"] = os.path.join(tmp_root, "missing_tla_home")
        cp_tc2 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", tc_json, "--out-dir", tc_ev, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, env=bad_env,
        )
        tc_auth_sha_after = hashlib.sha256(open(tc_auth, "rb").read()).hexdigest()
        ok_tc = (
            cp_tc1.returncode == 0
            and cp_tc2.returncode == 2
            and "NOT from this run" in cp_tc2.stderr
            and tc_auth_sha_before == tc_auth_sha_after
        )
        # 14) B2 Round 4: unclosed finish frame headers (LeaseLock lines 30/31/34, plus line 29 + 2199/2186 start)
        #     x (rc=124, 137) -> all FAIL / TLC_FINISH_TIMEOUT (never TIMEOUT_BUDGET); bad class/dup -> OUTPUT_TAMPER.
        l_lines = l_main_log.splitlines()
        unclosed_cases = [
            ("2193_l30", "\n".join(l_lines[:30]) + "\n"),
            ("2193_l31", "\n".join(l_lines[:31]) + "\n"),
            ("2193_l34", "\n".join(l_lines[:34]) + "\n"),
            ("2199_start", "\n".join(l_lines[:29]) + "\n@!@!@STARTMSG 2199:0 @!@!@\n4 states"),
            ("2186_start", "\n".join(l_lines[:29]) + "\n@!@!@STARTMSG 2186:0 @!@!@\nFinished in"),
        ]
        b2_r4_ok = True
        b2_r4_bad = []
        for idx_u, (uname, utxt) in enumerate(unclosed_cases):
            for frc in (124, 137):
                def _mock_unclosed_fin(cmd, cwd, timeout_sec, run_dir):
                    if "tla2sany.SANY" in cmd:
                        return (0, 0.05, False, "SANY ok")
                    return (frc, float(timeout_sec), False, utxt)
                globals()["run_isolated_cmd"] = _mock_unclosed_fin
                try:
                    ru = evaluate_model(lease_tla_p, 30, 2, False, target_idx=40 + idx_u * 2 + (0 if frc == 124 else 1))
                finally:
                    globals()["run_isolated_cmd"] = orig_run
                if not (ru["verdict"] == "FAIL" and ru["reason"] == "TLC_FINISH_TIMEOUT"):
                    b2_r4_ok = False
                    b2_r4_bad.append((uname, frc, ru["verdict"], ru["reason"]))
        # Verify unclosed bad-class 2193:3 returns OUTPUT_TAMPER.
        bad_cls_unclosed = "\n".join(l_lines[:29]) + "\n@!@!@STARTMSG 2193:3 @!@!@\n"
        p_bc = evaluate_tlc_timeout_output(bad_cls_unclosed, emit_stderr=False)
        if not (p_bc["verdict"] == "FAIL" and p_bc["reason"] == "OUTPUT_TAMPER"):
            b2_r4_ok = False
            b2_r4_bad.append(("2193_cls3", 124, p_bc["verdict"], p_bc["reason"]))
        # Verify genuine progress controls (2269 / 2190 / 2200) still yield TIMEOUT_BUDGET.
        for ctrl_code, ctrl_msg in (
            (2269, "Computed 256 initial states..."),
            (2190, "Finished computing initial states: 256 distinct states generated."),
            (2200, "Progress(2): 500 states generated, 200 distinct states found, 10 states left on queue."),
        ):
            ctrl_txt = (
                "@!@!@STARTMSG 2262:0 @!@!@\nTLC2\n@!@!@ENDMSG 2262 @!@!@\n"
                "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
                "@!@!@STARTMSG %d:0 @!@!@\n%s\n@!@!@ENDMSG %d @!@!@\n" % (ctrl_code, ctrl_msg, ctrl_code)
            )
            p_ctrl = evaluate_tlc_timeout_output(ctrl_txt, emit_stderr=False)
            if not (p_ctrl["verdict"] == "TIMEOUT" and p_ctrl["reason"] == "TIMEOUT_BUDGET"):
                b2_r4_ok = False
                b2_r4_bad.append(("ctrl_%d" % ctrl_code, 124, p_ctrl["verdict"], p_ctrl["reason"]))
        record("b2_r4_unclosed_finish_frames_not_rc3", b2_r4_ok, "bad=%s" % b2_r4_bad)

        # 15) B3 Round 4: Java checksum mismatch early exit returns rc=2, warns stale --json, preserves file.
        java_bad_home = os.path.join(tmp_root, "bad_java_home")
        os.makedirs(os.path.join(java_bad_home, "jre/bin"), exist_ok=True)
        os.makedirs(os.path.join(java_bad_home, "jre/lib/server"), exist_ok=True)
        real_tla_home = os.environ.get("TLA_HOME", os.path.expanduser("~/.local/share/tla"))
        shutil.copyfile(os.path.join(real_tla_home, "tla2tools.jar"), os.path.join(java_bad_home, "tla2tools.jar"))
        fake_java = os.path.join(java_bad_home, "jre/bin/java")
        with open(fake_java, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\necho fake\n")
        os.chmod(fake_java, 0o755)
        with open(os.path.join(java_bad_home, "jre/lib/server/libjvm.so"), "wb") as f:
            f.write(b"fake")
        jar_sha_real = hashlib.sha256(open(os.path.join(java_bad_home, "tla2tools.jar"), "rb").read()).hexdigest()
        with open(os.path.join(java_bad_home, "VERSIONS.txt"), "w", encoding="utf-8") as f:
            f.write("TLA_JAR_SHA256=%s\nJAVA_BIN_SHA256=deadbeef\nLIBJVM_SHA256=deadbeef\n" % jar_sha_real)
        jb_env = dict(os.environ)
        jb_env["TLA_HOME"] = java_bad_home
        jb_json = os.path.join(tmp_root, "b3_r4_jb_fixed.json")
        jb_ev = os.path.join(tmp_root, "b3_r4_jb_ev")
        cp_jb1 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", jb_json, "--out-dir", jb_ev, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        jb_sha_before = hashlib.sha256(open(jb_json, "rb").read()).hexdigest()
        cp_jb2 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", jb_json, "--out-dir", jb_ev, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, env=jb_env,
        )
        jb_sha_after = hashlib.sha256(open(jb_json, "rb").read()).hexdigest()
        ok_jb = (
            cp_jb1.returncode == 0
            and cp_jb2.returncode == 2
            and "checksum mismatch" in cp_jb2.stderr
            and "NOT from this run" in cp_jb2.stderr
            and jb_sha_before == jb_sha_after
        )
        record("b3_r4_java_mismatch_warns_stale_json", ok_jb, "rc=%d stderr=%r" % (cp_jb2.returncode, cp_jb2.stderr[:240]))

        # 16) B3 Round 4: model isolation workspace creation failure converges to CLI rc=2 and publishes error JSON.
        iso_json = os.path.join(tmp_root, "b3_r4_iso_fixed.json")
        iso_ev = os.path.join(tmp_root, "b3_r4_iso_ev")
        ro_work = os.path.join(tmp_root, "ro_tmpdir")
        os.makedirs(ro_work, exist_ok=True)
        # First create a valid owned JSON so we confirm error JSON replaces stale PASS via CLI.
        cp_iso1 = subprocess.run(
            ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", iso_json, "--out-dir", iso_ev, dup_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        # Trigger OSError specifically inside evaluate_model isolation dir creation via monkeypatched os.makedirs.
        orig_makedirs2 = os.makedirs
        def _deny_iso(path, mode=0o777, exist_ok=False):
            if os.path.basename(path).startswith("iso_"):
                raise PermissionError(13, "Permission denied", path)
            return orig_makedirs2(path, mode=mode, exist_ok=exist_ok)
        os.makedirs = _deny_iso
        try:
            r_iso = evaluate_model(dup_tla, 30, 2, False, target_idx=60)
        finally:
            os.makedirs = orig_makedirs2
        # Also test real CLI rc=2 via unwritable TMPDIR parent (when not root).
        iso_bad_tmp = os.path.join(tmp_root, "no_write_tmp")
        os.makedirs(iso_bad_tmp, exist_ok=True)
        os.chmod(iso_bad_tmp, 0o555)
        try:
            env_iso = dict(os.environ)
            env_iso["TMPDIR"] = iso_bad_tmp
            cp_iso2 = subprocess.run(
                ["bash", os.path.join(SCRIPT_DIR, "check_tla.sh"), "--json", iso_json, "--out-dir", iso_ev, dup_tla],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, env=env_iso,
            )
            ok_iso_cli = (os.geteuid() == 0) or (cp_iso2.returncode == 2 and "NOT from this run" in cp_iso2.stderr)
        finally:
            os.chmod(iso_bad_tmp, 0o755)
        ok_iso = (
            cp_iso1.returncode == 0
            and isinstance(r_iso, dict) and "usage_err" in r_iso
            and "model isolation workspace" in r_iso["usage_err"]
            and ok_iso_cli
        )
        record("b3_r4_iso_workspace_error_converges_rc2", ok_iso, "r_iso=%s cli_rc=%d" % (r_iso, cp_iso2.returncode))
        record("b3_r3_missing_toolchain_warns_stale_json", ok_tc, "rc=%d stderr=%r" % (cp_tc2.returncode, cp_tc2.stderr[:200]))
    except Exception as exc:
        record("sany_timeout_graded_fail_not_rc3", False, str(exc))
        record("tlc_timeout_with_violation_graded_fail", False, str(exc))
        record("b1_subrun_timeouts_never_count_or_pass", False, str(exc))
        record("m4_exact_cap_symlink_and_fifo", False, str(exc))
        record("b2_r3_finish_frames_timeout_not_rc3", False, str(exc))
        record("b3_r3_protect_historical_authoritative_json", False, str(exc))
        record("b3_r3_subrun_permission_error_converges_rc2", False, str(exc))
        record("b3_r3_missing_toolchain_warns_stale_json", False, str(exc))
        record("b2_r4_unclosed_finish_frames_not_rc3", False, str(exc))
        record("b3_r4_java_mismatch_warns_stale_json", False, str(exc))
        record("b3_r4_iso_workspace_error_converges_rc2", False, str(exc))

    globals()["EXPLORE_MODE"] = saved_explore
    return checks


def run_selftest():
    fix_root = os.path.join(SKILL_ROOT, "fixtures")
    exp_path = os.path.join(fix_root, "EXPECTED.tsv")
    if not os.path.isfile(exp_path):
        print("FAIL: missing fixtures/EXPECTED.tsv", file=sys.stderr)
        return 1

    expected = {}
    with open(exp_path, "r", encoding="utf-8") as f:
        lines = [l for l in f.read().splitlines() if l.strip()]
    if len(lines) < 2:
        print("FAIL: EXPECTED.tsv is empty", file=sys.stderr)
        return 1
    header = lines[0].split("\t")
    if header != ["name", "kind", "verdict", "reason", "min_distinct", "timeout"]:
        print("FAIL: bad EXPECTED.tsv header: %r" % header, file=sys.stderr)
        return 1

    for row in lines[1:]:
        cols = row.split("\t")
        if len(cols) != 6:
            print("FAIL: bad row in EXPECTED.tsv: %r" % row, file=sys.stderr)
            return 1
        nm, kind, verd, rsn, md_s, to_s = cols
        if nm in expected:
            print("FAIL: duplicate fixture name %s in EXPECTED.tsv" % nm, file=sys.stderr)
            return 1
        if kind not in ("model", "parser", "timeout_parser"):
            print("FAIL: bad kind %r for %s" % (kind, nm), file=sys.stderr)
            return 1
        expected[nm] = {
            "kind": kind,
            "verdict": verd,
            "reason": rsn,
            "min_distinct": int(md_s),
            "timeout": int(to_s),
        }

    actual_dirs = set()
    for entry in os.listdir(fix_root):
        ep = os.path.join(fix_root, entry)
        if entry == "EXPECTED.tsv":
            continue
        if not os.path.isdir(ep):
            print("FAIL: unexpected non-dir file in fixtures/: %s" % entry, file=sys.stderr)
            return 1
        actual_dirs.add(entry)

    missing_dirs = set(expected.keys()) - actual_dirs
    extra_dirs = actual_dirs - set(expected.keys())
    if missing_dirs or extra_dirs:
        print("FAIL: EXPECTED.tsv mismatch: missing_dirs=%s extra_dirs=%s" % (sorted(missing_dirs), sorted(extra_dirs)), file=sys.stderr)
        return 1

    all_ok = True
    results = []
    counts = {"pass_explored": [0, 0], "model_fail_timeout": [0, 0], "parser": [0, 0], "timeout_parser": [0, 0]}
    global EXPLORE_MODE
    saved_explore = EXPLORE_MODE

    for idx_nm, nm in enumerate(sorted(expected.keys()), 1):
        spec = expected[nm]
        fdir = os.path.join(fix_root, nm)
        if spec["kind"] in ("parser", "timeout_parser"):
            bucket = spec["kind"]
            counts[bucket][0] += 1
            raw_p = os.path.join(fdir, "raw.out")
            rc_p = os.path.join(fdir, "rc.txt")
            if not (os.path.isfile(raw_p) and os.path.isfile(rc_p)):
                print("FAIL: %s fixture %s missing raw.out or rc.txt" % (bucket, nm), file=sys.stderr)
                all_ok = False
                continue
            with open(raw_p, "r", encoding="utf-8") as f:
                raw_txt = f.read()
            with open(rc_p, "r", encoding="utf-8") as f:
                rc_val = int(f.read().strip())
            if bucket == "timeout_parser":
                pr = evaluate_tlc_timeout_output(raw_txt, mod_name=nm, emit_stderr=False)
            else:
                pr = parse_tlc_tool_output(raw_txt, rc_val)
            matched = (pr["verdict"] == spec["verdict"] and pr["reason"] == spec["reason"])
            if matched:
                counts[bucket][1] += 1
            else:
                all_ok = False
            res_rec = {
                "name": nm, "verdict": pr["verdict"], "reason": pr["reason"],
                "distinct": pr.get("distinct", 0), "generated": pr.get("generated", 0),
                "depth": pr.get("depth", 0), "witness": "NA", "targets_witnessed": "NA",
                "unwitnessed": "none", "reach": "NA", "deadlock_check": "NA",
                "min_distinct": spec["min_distinct"], "tlc_rc": rc_val, "jre": JRE_STATUS,
                "sha256": hashlib.sha256(raw_txt.encode("utf-8")).hexdigest(),
                "detail": pr.get("detail", ""), "progress_hint": pr.get("progress_hint", ""),
                "constants": {}, "runs": [],
            }
            results.append(res_rec)
            print("SELFTEST %s kind=%s match=%s got=(%s,%s) expected=(%s,%s)" % (
                nm, bucket, matched, pr["verdict"], pr["reason"], spec["verdict"], spec["reason"]
            ))
        else:
            bucket = "pass_explored" if spec["verdict"] in ("PASS", "EXPLORED") else "model_fail_timeout"
            counts[bucket][0] += 1
            tlas = [f for f in os.listdir(fdir) if f.endswith(".tla")]
            target_tla = os.path.join(fdir, nm + ".tla")
            if not os.path.isfile(target_tla):
                if len(tlas) == 1:
                    target_tla = os.path.join(fdir, tlas[0])
                else:
                    print("FAIL: model fixture %s missing %s.tla" % (nm, nm), file=sys.stderr)
                    all_ok = False
                    continue
            EXPLORE_MODE = (spec["verdict"] == "EXPLORED")
            r = evaluate_model(target_tla, spec["timeout"], spec["min_distinct"], EXPLORE_MODE, target_idx=idx_nm)
            if "usage_err" in r:
                print("SELFTEST %s kind=model usage_err=%s" % (nm, r["usage_err"]))
                all_ok = False
                continue
            matched = (r["verdict"] == spec["verdict"] and r["reason"] == spec["reason"])
            if matched:
                counts[bucket][1] += 1
            else:
                all_ok = False
            results.append(r)
            print("SELFTEST %s kind=model match=%s got=(%s,%s) expected=(%s,%s) | %s" % (
                nm, matched, r["verdict"], r["reason"], spec["verdict"], spec["reason"], format_result_line(r)
            ))

    EXPLORE_MODE = saved_explore
    v11_checks = run_v11_internal_checks()
    v11_passed = sum(1 for _, ok, _ in v11_checks if ok)
    if v11_passed != len(v11_checks):
        all_ok = False
    counts["v11_checks"] = [len(v11_checks), v11_passed]

    if JSON_OUT:
        payload = {
            "tool": "check_tla.sh",
            "selftest": True,
            "run_id": RUN_ID,
            "tla2tools_version": TLC_VER,
            "tla2tools_sha256": JAR_SHA256,
            "jre_version": JAVA_VER,
            "jre_status": JRE_STATUS,
            "out_dir": RUN_OUT_DIR,
            "resources": {"workers": TLC_WORKERS, "max_heap": MAX_HEAP, "timeout_sec": DEFAULT_TIMEOUT},
            "all_matched": all_ok,
            "category_counts": counts,
            "results": results,
            "v11_checks": [{"name": n, "passed": ok, "detail": d} for n, ok, d in v11_checks],
        }
        jok, jerr = validate_json_out_path(JSON_OUT, [], OUT_DIR)
        if not jok:
            print("ERROR: %s" % jerr, file=sys.stderr)
            publish_json_outputs(payload, JSON_OUT, False, [])
            return 2
        if not publish_json_outputs(payload, JSON_OUT, True, []):
            return 2
    if EVIDENCE_AUTO:
        print("EVIDENCE_DIR=%s" % RUN_OUT_DIR)
    print("SELFTEST_CATEGORIES pass_explored=%d/%d model_fail_timeout=%d/%d parser=%d/%d timeout_parser=%d/%d v11_checks=%d/%d" % (
        counts["pass_explored"][1], counts["pass_explored"][0],
        counts["model_fail_timeout"][1], counts["model_fail_timeout"][0],
        counts["parser"][1], counts["parser"][0],
        counts["timeout_parser"][1], counts["timeout_parser"][0],
        v11_passed, len(v11_checks),
    ))
    print("SELFTEST_SUMMARY total=%d passed=%s" % (len(expected) + len(v11_checks), "YES" if all_ok else "NO"))
    return 0 if all_ok else 1


def main():
    try:
        os.makedirs(RUN_OUT_DIR, exist_ok=True)
    except OSError as exc:
        print("ERROR: failed to create run output directory %s: %s" % (RUN_OUT_DIR, exc), file=sys.stderr)
        if JSON_OUT:
            print("ERROR: previous --json file (if any) at %s is STALE and NOT from this run" % JSON_OUT, file=sys.stderr)
        sys.exit(2)

    if SELFTEST_MODE:
        sys.exit(run_selftest())

    targets = sys.argv[1:]
    protected_paths = list(targets)
    json_validated = False

    def fail_early(err_msg):
        print("ERROR: %s" % err_msg, file=sys.stderr)
        if JSON_OUT:
            err_payload = {
                "tool": "check_tla.sh",
                "status": "error",
                "rc": 2,
                "run_id": RUN_ID,
                "out_dir": RUN_OUT_DIR,
                "error": err_msg,
                "results": [],
            }
            if not json_validated:
                ok_j, _ = validate_json_out_path(JSON_OUT, protected_paths, OUT_DIR)
                publish_json_outputs(err_payload, JSON_OUT, ok_j, protected_paths)
            else:
                publish_json_outputs(err_payload, JSON_OUT, True, protected_paths)
        sys.exit(2)

    if JSON_SET and not JSON_OUT:
        fail_early("--json path must not be empty")

    tla_files = []
    for t in targets:
        if os.path.islink(t):
            fail_early("target cannot be a symlink: %s" % t)
        if os.path.isdir(t):
            tlas = sorted([f for f in os.listdir(t) if f.endswith(".tla")])
            if len(tlas) != 1:
                fail_early("directory %s must contain exactly 1 .tla file (found %d)" % (t, len(tlas)))
            tf_path = os.path.join(t, tlas[0])
            tla_files.append(tf_path)
            protected_paths.append(tf_path)
        elif os.path.isfile(t):
            tla_files.append(t)
        else:
            fail_early("target not found: %s" % t)

    for tf in tla_files:
        td = os.path.dirname(os.path.abspath(tf))
        bn = os.path.basename(tf)
        if bn.endswith(".tla"):
            mn = bn[:-4]
            protected_paths.append(os.path.join(td, mn + ".cfg"))
            protected_paths.append(os.path.join(td, mn + ".gate"))

    if JSON_OUT:
        jok, jerr = validate_json_out_path(JSON_OUT, protected_paths, OUT_DIR)
        if not jok:
            print("ERROR: %s" % jerr, file=sys.stderr)
            print("ERROR: previous --json file (if any) at %s was NOT overwritten" % JSON_OUT, file=sys.stderr)
            sys.exit(2)
        json_validated = True

    results = []
    has_fail = False
    has_timeout = False
    all_explored = True

    for target_idx, tf in enumerate(tla_files, 1):
        r = evaluate_model(tf, DEFAULT_TIMEOUT, DEFAULT_MIN_DISTINCT, EXPLORE_MODE, target_idx=target_idx)
        if "usage_err" in r:
            fail_early(r["usage_err"])
        results.append(r)
        print(format_result_line(r))
        if r["verdict"] == "FAIL":
            has_fail = True
            all_explored = False
        elif r["verdict"] == "TIMEOUT":
            has_timeout = True
            all_explored = False
        elif r["verdict"] != "EXPLORED":
            all_explored = False

    payload = {
        "tool": "check_tla.sh",
        "explore": EXPLORE_MODE,
        "run_id": RUN_ID,
        "tla2tools_version": TLC_VER,
        "tla2tools_sha256": JAR_SHA256,
        "jre_version": JAVA_VER,
        "jre_status": JRE_STATUS,
        "out_dir": RUN_OUT_DIR,
        "resources": {"workers": TLC_WORKERS, "max_heap": MAX_HEAP, "timeout_sec": DEFAULT_TIMEOUT},
        "results": results,
    }
    if not publish_json_outputs(payload, JSON_OUT, json_validated, protected_paths):
        sys.exit(2)

    if EVIDENCE_AUTO:
        print("EVIDENCE_DIR=%s" % RUN_OUT_DIR)

    if has_fail:
        sys.exit(1)
    if has_timeout:
        sys.exit(3)
    if EXPLORE_MODE and all_explored:
        sys.exit(4)
    sys.exit(0)


if __name__ == "__main__":
    main()
PY
