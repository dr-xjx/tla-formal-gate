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
OUT_DIR=""
TARGETS=()

usage_err() {
  echo "ERROR: $*" >&2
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
      JSON_OUT="$2"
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
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 not found" >&2; exit 2; }
if command -v timeout >/dev/null 2>&1; then
  TIMEOUT_BIN="$(command -v timeout)"
elif command -v gtimeout >/dev/null 2>&1; then
  TIMEOUT_BIN="$(command -v gtimeout)"
else
  echo "ERROR: timeout (or gtimeout) not found" >&2
  exit 2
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
  echo "ERROR: neither sha256sum nor shasum found" >&2
  exit 2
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
    echo "ERROR: TLA_JAR missing or symlink at $JAR_PATH" >&2
    exit 2
  fi
  CUR_JAR_SHA256="$(sha256_file "$JAR_PATH")"
  if [ "$CUR_JAR_SHA256" != "$EXPECTED_JAR_SHA256" ]; then
    echo "ERROR: TLA_JAR checksum mismatch at $JAR_PATH (expected $EXPECTED_JAR_SHA256, got $CUR_JAR_SHA256)" >&2
    exit 2
  fi
fi

if [ ! -f "$VERSIONS_FILE" ] || [ -L "$VERSIONS_FILE" ]; then
  echo "ERROR: TLA+ toolchain missing or unverified ($VERSIONS_FILE); run: bash $SCRIPT_DIR/install_toolchain.sh" >&2
  exit 2
fi
if [ ! -f "$JAR_PATH" ] || [ -L "$JAR_PATH" ]; then
  echo "ERROR: tla2tools.jar missing or symlink at $JAR_PATH; run: bash $SCRIPT_DIR/install_toolchain.sh" >&2
  exit 2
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
  echo "ERROR: tla2tools.jar checksum mismatch at $JAR_PATH; run: bash $SCRIPT_DIR/install_toolchain.sh" >&2
  exit 2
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
    echo "ERROR: installed JRE java binary checksum mismatch at $PREF_JAVA; run: bash $SCRIPT_DIR/install_toolchain.sh" >&2
    exit 2
  fi
  if [ -n "$REC_LIBJVM_SHA256" ] && [ "$CUR_LIBJVM_SHA256" != "$REC_LIBJVM_SHA256" ]; then
    echo "ERROR: installed JRE libjvm checksum mismatch at $PREF_LIBJVM; run: bash $SCRIPT_DIR/install_toolchain.sh" >&2
    exit 2
  fi
  JAVA_BIN="$PREF_JAVA"
  JRE_STATUS="verified"
elif [ "$REC_JAVA_MODE" = "system" ] && [ -n "$REC_SYS_JAVA" ]; then
  # 受控系统 Java 模式（由 install_toolchain.sh --use-system-java 登记，仍要求 >= 17 与散列校验）
  if [ ! -x "$REC_SYS_JAVA" ] || [ ! -f "$REC_SYS_JAVA" ] || [ -L "$REC_SYS_JAVA" ]; then
    echo "ERROR: registered system java missing or symlinked ($REC_SYS_JAVA); rerun install_toolchain.sh --use-system-java" >&2
    exit 2
  fi
  SYS_MAJ="$(query_java_major "$REC_SYS_JAVA")"
  if [ "$SYS_MAJ" -lt 17 ]; then
    echo "ERROR: registered system java must be >= 17 (got major=$SYS_MAJ): $REC_SYS_JAVA" >&2
    exit 2
  fi
  CUR_JAVA_SHA256="$(sha256_file "$REC_SYS_JAVA")"
  if [ -z "$REC_JAVA_SHA256" ] || [ "$CUR_JAVA_SHA256" != "$REC_JAVA_SHA256" ]; then
    echo "ERROR: registered system java checksum mismatch ($REC_SYS_JAVA); rerun install_toolchain.sh --use-system-java" >&2
    exit 2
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
      echo "ERROR: registered system libjvm mismatch; rerun install_toolchain.sh --use-system-java" >&2
      exit 2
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
      echo "ERROR: TLA_ALLOW_SYSTEM_JAVA=1 requires java >= 17 (got major=$CAND_MAJ): $CAND_JAVA" >&2
      exit 2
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
  echo "ERROR: verified JRE missing under $TLA_HOME/jre; run: bash $SCRIPT_DIR/install_toolchain.sh (or --use-system-java)" >&2
  exit 2
fi

JAVA_VERSION_LINE="$(env -i PATH=/usr/bin:/bin "$JAVA_BIN" -version 2>&1 | awk 'NR==1 {print; exit}')"
if [ -z "$JAVA_VERSION_LINE" ]; then
  echo "ERROR: failed to query java -version from $JAVA_BIN" >&2
  exit 2
fi

if [ "$VERSION_MODE" -eq 1 ]; then
  printf 'java: %s (jre=%s)\n' "$JAVA_VERSION_LINE" "$JRE_STATUS"
  printf 'tla2tools: %s [v1.8.0 Latest, rev 7c00e6c, build 2026.12.16]\n' "${REC_TLC_VER:-TLC2 Version 2026.12.16.022133 (rev: 7c00e6c)}"
  printf 'tla2tools_sha256: %s\n' "$CUR_JAR_SHA256"
  exit 0
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/check_tla_work.XXXXXX")"
EVIDENCE_AUTO=0
if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/check_tla_evidence.XXXXXX")"
  EVIDENCE_AUTO=1
else
  mkdir -p "$OUT_DIR"
fi

cleanup() {
  if [ -n "$WORK_TMP" ] && [ -d "$WORK_TMP" ]; then
    rm -rf "$WORK_TMP"
  fi
}
trap cleanup EXIT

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
import subprocess
import sys
import time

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

MAX_TLA_LINES = 250
MAX_TLA_BYTES = 16384
MAX_TLA_LINE_BYTES = 300
MAX_CFG_LINES = 60
MAX_GATE_LINES = 40
MAX_TLC_OUT_BYTES = 50 * 1024 * 1024
SANY_TIMEOUT = 60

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
    stats_tuples = set()
    error_frames = []
    rejected_warn_frames = []
    unknown_frames = []
    has_2122 = False
    has_2218 = False
    back_state_nums = []
    state_frame_count = 0

    for fr in frames:
        c = fr["code"]
        cls = fr["cls"]
        txt = fr["text"]
        if c not in KNOWN_DECISIVE_ERRORS and c not in KNOWN_INFO_OR_TRACE:
            unknown_frames.append(fr)
        if c == 2185:
            start_frames += 1
        elif c == 2193:
            success_frames += 1
        elif c == 2186:
            finished_frames += 1
        elif c == 2199:
            stats_frames += 1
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


def evaluate_model(tla_path, timeout_sec, min_distinct, explore):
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

    if os.path.islink(cfg_src):
        return {
            "name": mod_name, "verdict": "FAIL", "reason": "ILLEGAL_CFG",
            "distinct": 0, "generated": 0, "depth": 0,
            "witness": "NA", "targets_witnessed": "0/0", "unwitnessed": "none",
            "reach": "NA", "deadlock_check": "on",
            "min_distinct": min_distinct, "tlc_rc": -1, "jre": JRE_STATUS, "sha256": "",
            "detail": "symlinked .cfg forbidden",
        }
    if os.path.islink(gate_src):
        return {
            "name": mod_name, "verdict": "FAIL", "reason": "ILLEGAL_WITNESS",
            "distinct": 0, "generated": 0, "depth": 0,
            "witness": "NA", "targets_witnessed": "0/0", "unwitnessed": "none",
            "reach": "NA", "deadlock_check": "on",
            "min_distinct": min_distinct, "tlc_rc": -1, "jre": JRE_STATUS, "sha256": "",
            "detail": "symlinked .gate forbidden",
        }

    iso_dir = os.path.join(WORK_TMP, "iso_" + mod_name + "_" + str(int(time.time() * 1e6)))
    os.makedirs(iso_dir, exist_ok=True)
    iso_tla = os.path.join(iso_dir, mod_name + ".tla")
    shutil.copyfile(tla_path, iso_tla)

    has_cfg = os.path.isfile(cfg_src)
    iso_cfg = os.path.join(iso_dir, mod_name + ".cfg")
    if has_cfg:
        shutil.copyfile(cfg_src, iso_cfg)

    has_gate = os.path.isfile(gate_src)
    iso_gate = os.path.join(iso_dir, mod_name + ".gate")
    if has_gate:
        shutil.copyfile(gate_src, iso_gate)

    h = hashlib.sha256()
    with open(iso_tla, "rb") as f:
        tla_bytes = f.read()
    h.update(tla_bytes)
    cfg_bytes = b""
    if has_cfg:
        with open(iso_cfg, "rb") as f:
            cfg_bytes = f.read()
    h.update(b"\x00CFG\x00" + cfg_bytes)
    gate_bytes = b""
    if has_gate:
        with open(iso_gate, "rb") as f:
            gate_bytes = f.read()
    h.update(b"\x00GATE\x00" + gate_bytes)
    bundle_sha = h.hexdigest()

    ev_model_dir = os.path.join(OUT_DIR, mod_name)
    os.makedirs(ev_model_dir, exist_ok=True)
    run_counter = [0]

    def make_res(verdict, reason, distinct=0, generated=0, depth=0, witness="NA", tw="0/0", uw="none", reach="NA", dl="on", tlc_rc=-1, detail="", runs=None, consts=None, progress_hint=""):
        return {
            "name": mod_name,
            "verdict": verdict,
            "reason": reason,
            "distinct": distinct,
            "generated": generated,
            "depth": depth,
            "witness": witness,
            "targets_witnessed": tw,
            "unwitnessed": uw,
            "reach": reach,
            "deadlock_check": dl,
            "min_distinct": min_distinct,
            "tlc_rc": tlc_rc,
            "jre": JRE_STATUS,
            "sha256": bundle_sha,
            "detail": detail,
            "progress_hint": progress_hint,
            "constants": consts or {},
            "runs": runs or [],
        }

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
    default_tw = "0/%d" % (len(cfg_info["invariants"]) + len(cfg_info["properties"]))

    # Step 6 & 7: Targets & Fairness
    err, msg, spec_info = check_targets_and_fairness(parsed_tla, cfg_info)
    if err:
        return make_res("FAIL", err, tw=default_tw, dl=dl_str, detail=msg, consts=cfg_info["constants"])

    # Step 8: Gate & Witness dependency
    gate_text = None
    if has_gate:
        try:
            gate_text = gate_bytes.decode("utf-8")
        except UnicodeDecodeError:
            return make_res("FAIL", "ILLEGAL_WITNESS", tw=default_tw, dl=dl_str, detail="non-UTF-8 gate", consts=cfg_info["constants"])
    err, msg, gate_info = parse_and_audit_gate(gate_text, parsed_tla, cfg_info, spec_info, EXPLORE_MODE)
    if err:
        return make_res("FAIL", err, tw=default_tw, dl=dl_str, detail=msg, consts=cfg_info["constants"])

    tw_str = gate_info["targets_witnessed_str"]
    uw_str = gate_info["unwitnessed_str"]
    runs_meta = []

    def exec_tlc_run(label, cfg_content, tla_content=None, check_vacuous=True):
        run_counter[0] += 1
        rdir = os.path.join(ev_model_dir, "run-%02d-%s" % (run_counter[0], label))
        os.makedirs(rdir, exist_ok=True)
        run_iso = os.path.join(iso_dir, "exec_%02d" % run_counter[0])
        os.makedirs(run_iso, exist_ok=True)
        meta_dir = os.path.join(run_iso, "meta")
        java_tmp = os.path.join(run_iso, "java_tmp")
        os.makedirs(meta_dir, exist_ok=True)
        os.makedirs(java_tmp, exist_ok=True)
        tla_f = os.path.join(run_iso, mod_name + ".tla")
        cfg_f = os.path.join(run_iso, mod_name + ".cfg")
        with open(tla_f, "wb") as f:
            f.write(tla_content.encode("utf-8") if tla_content is not None else tla_bytes)
        with open(cfg_f, "w", encoding="utf-8") as f:
            f.write(cfg_content)

        sany_rc, sany_el, sany_ov, sany_out = run_isolated_cmd(
            [JAVA_BIN, "-Xmx2g", "-Djava.io.tmpdir=" + java_tmp, "-cp", JAR_PATH, "tla2sany.SANY", "-error-codes", mod_name + ".tla"],
            run_iso, SANY_TIMEOUT, run_iso,
        )
        sany_log = os.path.join(rdir, "sany.out")
        with open(sany_log, "w", encoding="utf-8") as f:
            f.write(sany_out)
        if sany_ov:
            return {"verdict": "FAIL", "reason": "TLC_ERROR", "rc": sany_rc, "out_path": sany_log, "detail": "SANY output overflow"}
        if sany_rc == 124 or (sany_rc == 137 and sany_el >= SANY_TIMEOUT):
            return {"verdict": "TIMEOUT", "reason": "TIMEOUT_BUDGET", "rc": sany_rc, "out_path": sany_log, "progress_hint": "SANY timed out"}
        if sany_rc != 0:
            return {"verdict": "FAIL", "reason": "SANY_ERROR", "rc": sany_rc, "out_path": sany_log}

        tlc_rc, tlc_el, tlc_ov, tlc_out = run_isolated_cmd(
            [JAVA_BIN, "-Xmx2g", "-Djava.io.tmpdir=" + java_tmp, "-cp", JAR_PATH, "tlc2.TLC", "-tool", "-workers", "1", "-cleanup", "-metadir", meta_dir, "-config", cfg_f, mod_name],
            run_iso, timeout_sec, run_iso,
        )
        tlc_log = os.path.join(rdir, "tlc.out")
        with open(tlc_log, "w", encoding="utf-8") as f:
            f.write(tlc_out)
        with open(os.path.join(rdir, "rc.txt"), "w", encoding="utf-8") as f:
            f.write(str(tlc_rc) + "\n")

        if tlc_ov:
            parsed = {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "TLC output > 50MB", "distinct": 0, "generated": 0, "depth": 0, "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0}
        elif tlc_rc == 124 or (tlc_rc == 137 and tlc_el >= timeout_sec):
            ph = extract_progress_hint(tlc_out)
            parsed = {"verdict": "TIMEOUT", "reason": "TIMEOUT_BUDGET", "detail": ("progress_hint: " + ph) if ph else "", "progress_hint": ph, "distinct": 0, "generated": 0, "depth": 0, "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0}
            if ph:
                print("TIMEOUT_PROGRESS %s: %s" % (mod_name, ph), file=sys.stderr)
        elif tlc_rc == 137 or tlc_rc < 0:
            parsed = {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "external kill or signal rc=%d" % tlc_rc, "distinct": 0, "generated": 0, "depth": 0, "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0}
        else:
            parsed = parse_tlc_tool_output(tlc_out, tlc_rc, check_vacuous=check_vacuous)

        parsed["rc"] = tlc_rc
        parsed["out_path"] = tlc_log
        runs_meta.append({"label": label, "rc": tlc_rc, "reason": parsed["reason"], "out_path": tlc_log})
        return parsed

    # Main run
    main_res = exec_tlc_run("main", cfg_text)
    if main_res["verdict"] != "PASS":
        return make_res(
            main_res["verdict"], main_res["reason"],
            distinct=main_res.get("distinct", 0),
            generated=main_res.get("generated", 0),
            depth=main_res.get("depth", 0),
            tw=tw_str, uw=uw_str, dl=dl_str, tlc_rc=main_res["rc"],
            detail=main_res.get("detail", ""),
            progress_hint=main_res.get("progress_hint", ""),
            runs=runs_meta, consts=cfg_info["constants"],
        )

    main_dist = main_res["distinct"]
    main_gen = main_res["generated"]
    main_depth = main_res["depth"]
    if main_dist < min_distinct:
        return make_res(
            "FAIL", "VACUOUS_STATES",
            distinct=main_dist, generated=main_gen, depth=main_depth,
            tw=tw_str, uw=uw_str, dl=dl_str, tlc_rc=main_res["rc"],
            detail="distinct %d < min_distinct %d" % (main_dist, min_distinct),
            runs=runs_meta, consts=cfg_info["constants"],
        )

    if EXPLORE_MODE:
        return make_res(
            "EXPLORED", "OK",
            distinct=main_dist, generated=main_gen, depth=main_depth,
            witness="NA", tw=tw_str, uw=uw_str, reach="NA", dl=dl_str, tlc_rc=main_res["rc"],
            runs=runs_meta, consts=cfg_info["constants"],
        )

    # Witness runs with depth-of-defense cfg re-audit
    w_total = len(gate_info["witnesses"])
    w_caught = 0
    for idx, (mval, target) in enumerate(gate_info["witnesses"], 1):
        only_prop = target[len("PROPERTY:"):] if target.startswith("PROPERTY:") else None
        w_cfg = write_cfg_from_info(cfg_info, mutation_override=mval, only_property=only_prop)
        safe_ok, safe_msg = verify_generated_cfg_safety(w_cfg, parsed_tla, cfg_info)
        if not safe_ok:
            return make_res(
                "FAIL", "ILLEGAL_WITNESS",
                distinct=main_dist, generated=main_gen, depth=main_depth,
                witness="%d/%d CAUGHT" % (w_caught, w_total),
                tw=tw_str, uw=uw_str, reach="NA", dl=dl_str, tlc_rc=-1,
                detail=safe_msg, runs=runs_meta, consts=cfg_info["constants"],
            )

        w_res = exec_tlc_run("witness_%d" % idx, w_cfg, check_vacuous=False)
        caught = False
        if target.startswith("INVARIANT:"):
            tname = target[len("INVARIANT:"):]
            caught = (w_res["reason"] == "VIOLATION_INVARIANT" and w_res.get("violated_name") == tname)
        elif target.startswith("PROPERTY:"):
            tname = target[len("PROPERTY:"):]
            caught = (
                w_res["reason"] == "VIOLATION_TEMPORAL"
                and w_res.get("violated_name") == tname
                and (w_res.get("has_2122") or w_res.get("has_2218"))
            )
        elif target == "DEADLOCK":
            caught = (
                cfg_info["deadlock_check"]
                and w_res["reason"] == "DEADLOCK"
                and w_res.get("state_frame_count", 0) >= 2
            )

        if not caught:
            return make_res(
                "FAIL", "WITNESS_NOT_CAUGHT",
                distinct=main_dist, generated=main_gen, depth=main_depth,
                witness="%d/%d CAUGHT" % (w_caught, w_total),
                tw=tw_str, uw=uw_str, reach="NA", dl=dl_str, tlc_rc=w_res["rc"],
                detail="witness %s %s got %s (%s, frames=%d)" % (
                    mval, target, w_res["reason"], w_res.get("violated_name", ""), w_res.get("state_frame_count", 0)
                ),
                runs=runs_meta, consts=cfg_info["constants"],
            )
        w_caught += 1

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
                    tw=tw_str, uw=uw_str, reach="%d/%d" % (r_reached, r_total), dl=dl_str, tlc_rc=-1,
                    detail=safe_msg, runs=runs_meta, consts=cfg_info["constants"],
                )
            r_res = exec_tlc_run("reach_%d_%s" % (idx, pred), r_cfg, tla_content=mod_tla, check_vacuous=False)
            if r_res["reason"] != "VIOLATION_INVARIANT" or r_res.get("violated_name") != op_name:
                return make_res(
                    "FAIL", "UNREACHED_ANTECEDENT",
                    distinct=main_dist, generated=main_gen, depth=main_depth,
                    witness="%d/%d CAUGHT" % (w_caught, w_total),
                    tw=tw_str, uw=uw_str, reach="%d/%d" % (r_reached, r_total),
                    dl=dl_str, tlc_rc=r_res["rc"],
                    detail="REACH %s not reached (got %s)" % (pred, r_res["reason"]),
                    runs=runs_meta, consts=cfg_info["constants"],
                )
            r_reached += 1
        reach_str = "%d/%d" % (r_reached, r_total)

    return make_res(
        "PASS", "OK",
        distinct=main_dist, generated=main_gen, depth=main_depth,
        witness="%d/%d CAUGHT" % (w_caught, w_total),
        tw=tw_str, uw=uw_str, reach=reach_str, dl=dl_str, tlc_rc=main_res["rc"],
        runs=runs_meta, consts=cfg_info["constants"],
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
        if kind not in ("model", "parser"):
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
    counts = {"pass_explored": [0, 0], "model_fail_timeout": [0, 0], "parser": [0, 0]}
    global EXPLORE_MODE
    saved_explore = EXPLORE_MODE

    for nm in sorted(expected.keys()):
        spec = expected[nm]
        fdir = os.path.join(fix_root, nm)
        if spec["kind"] == "parser":
            counts["parser"][0] += 1
            raw_p = os.path.join(fdir, "raw.out")
            rc_p = os.path.join(fdir, "rc.txt")
            if not (os.path.isfile(raw_p) and os.path.isfile(rc_p)):
                print("FAIL: parser fixture %s missing raw.out or rc.txt" % nm, file=sys.stderr)
                all_ok = False
                continue
            with open(raw_p, "r", encoding="utf-8") as f:
                raw_txt = f.read()
            with open(rc_p, "r", encoding="utf-8") as f:
                rc_val = int(f.read().strip())
            pr = parse_tlc_tool_output(raw_txt, rc_val)
            matched = (pr["verdict"] == spec["verdict"] and pr["reason"] == spec["reason"])
            if matched:
                counts["parser"][1] += 1
            else:
                all_ok = False
            res_rec = {
                "name": nm, "verdict": pr["verdict"], "reason": pr["reason"],
                "distinct": pr.get("distinct", 0), "generated": pr.get("generated", 0),
                "depth": pr.get("depth", 0), "witness": "NA", "targets_witnessed": "NA",
                "unwitnessed": "none", "reach": "NA", "deadlock_check": "NA",
                "min_distinct": spec["min_distinct"], "tlc_rc": rc_val, "jre": JRE_STATUS,
                "sha256": hashlib.sha256(raw_txt.encode("utf-8")).hexdigest(),
                "detail": pr.get("detail", ""), "constants": {}, "runs": [],
            }
            results.append(res_rec)
            print("SELFTEST %s kind=parser match=%s got=(%s,%s) expected=(%s,%s)" % (
                nm, matched, pr["verdict"], pr["reason"], spec["verdict"], spec["reason"]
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
            r = evaluate_model(target_tla, spec["timeout"], spec["min_distinct"], EXPLORE_MODE)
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
    if JSON_OUT:
        payload = {
            "tool": "check_tla.sh",
            "selftest": True,
            "tla2tools_version": TLC_VER,
            "tla2tools_sha256": JAR_SHA256,
            "jre_version": JAVA_VER,
            "jre_status": JRE_STATUS,
            "out_dir": OUT_DIR,
            "all_matched": all_ok,
            "category_counts": counts,
            "results": results,
        }
        with open(JSON_OUT, "w", encoding="utf-8") as f:
            json.dump(payload, f, indent=2, ensure_ascii=False)
    if EVIDENCE_AUTO:
        print("EVIDENCE_DIR=%s" % OUT_DIR)
    print("SELFTEST_CATEGORIES pass_explored=%d/%d model_fail_timeout=%d/%d parser=%d/%d" % (
        counts["pass_explored"][1], counts["pass_explored"][0],
        counts["model_fail_timeout"][1], counts["model_fail_timeout"][0],
        counts["parser"][1], counts["parser"][0],
    ))
    print("SELFTEST_SUMMARY total=%d passed=%s" % (len(expected), "YES" if all_ok else "NO"))
    return 0 if all_ok else 1


def main():
    if SELFTEST_MODE:
        sys.exit(run_selftest())

    targets = sys.argv[1:]
    tla_files = []
    for t in targets:
        if os.path.islink(t):
            print("ERROR: target cannot be a symlink: %s" % t, file=sys.stderr)
            sys.exit(2)
        if os.path.isdir(t):
            tlas = sorted([f for f in os.listdir(t) if f.endswith(".tla")])
            if len(tlas) != 1:
                print("ERROR: directory %s must contain exactly 1 .tla file (found %d)" % (t, len(tlas)), file=sys.stderr)
                sys.exit(2)
            tla_files.append(os.path.join(t, tlas[0]))
        elif os.path.isfile(t):
            tla_files.append(t)
        else:
            print("ERROR: target not found: %s" % t, file=sys.stderr)
            sys.exit(2)

    results = []
    has_fail = False
    has_timeout = False
    all_explored = True

    for tf in tla_files:
        r = evaluate_model(tf, DEFAULT_TIMEOUT, DEFAULT_MIN_DISTINCT, EXPLORE_MODE)
        if "usage_err" in r:
            print("ERROR: %s" % r["usage_err"], file=sys.stderr)
            sys.exit(2)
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

    if JSON_OUT:
        payload = {
            "tool": "check_tla.sh",
            "explore": EXPLORE_MODE,
            "tla2tools_version": TLC_VER,
            "tla2tools_sha256": JAR_SHA256,
            "jre_version": JAVA_VER,
            "jre_status": JRE_STATUS,
            "out_dir": OUT_DIR,
            "results": results,
        }
        with open(JSON_OUT, "w", encoding="utf-8") as f:
            json.dump(payload, f, indent=2, ensure_ascii=False)

    if EVIDENCE_AUTO:
        print("EVIDENCE_DIR=%s" % OUT_DIR)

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
