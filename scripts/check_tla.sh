#!/usr/bin/env bash
# 本脚本为「受限子集词法/配置审计 + TLC 机器协议审计 + 参数化变异见证 + 关键前件可达性」的组合，
# 是门禁通过的必要条件；完整证据另需 MAPPING.md 与人工/独立复核。
# 用法:
#   check_tla.sh [--timeout SEC] [--min-distinct N] [--subject current_code|proposed_fix|design_spec] [--json OUT.json] [--out-dir DIR] <Model.tla | dir> [...]
#   check_tla.sh --explore [--timeout SEC] [--min-distinct N] [--subject current_code|proposed_fix|design_spec] [--json OUT.json] [--out-dir DIR] <Model.tla | dir> [...]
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
SUBJECT="unspecified"
SUBJECT_SET=0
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
    --subject)
      [ "$#" -ge 2 ] || usage_err "--subject requires an argument (current_code|proposed_fix|design_spec)"
      if [ "$SUBJECT_SET" -eq 1 ]; then
        usage_err "duplicate --subject option"
      fi
      case "$2" in
        current_code|proposed_fix|design_spec)
          SUBJECT="$2"
          SUBJECT_SET=1
          ;;
        *)
          usage_err "invalid --subject value: $2 (expected current_code|proposed_fix|design_spec)"
          ;;
      esac
      shift 2
      ;;
    --subject=*)
      val="${1#--subject=}"
      if [ "$SUBJECT_SET" -eq 1 ]; then
        usage_err "duplicate --subject option"
      fi
      case "$val" in
        current_code|proposed_fix|design_spec)
          SUBJECT="$val"
          SUBJECT_SET=1
          ;;
        *)
          usage_err "invalid --subject value: $val (expected current_code|proposed_fix|design_spec)"
          ;;
      esac
      shift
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

if [ "$REC_JAVA_MODE" = "system" ]; then
  # 受控系统 Java 模式：按 VERSIONS.txt 登记模式一致选用，绝不误捡残留捆绑 JRE，且强制要求 java/libjvm 摘要齐全
  if [ -z "$REC_SYS_JAVA" ] || [ ! -x "$REC_SYS_JAVA" ] || [ ! -f "$REC_SYS_JAVA" ] || [ -L "$REC_SYS_JAVA" ]; then
    usage_err "registered system java missing or symlinked ($REC_SYS_JAVA); rerun install_toolchain.sh --use-system-java"
  fi
  SYS_MAJ="$(query_java_major "$REC_SYS_JAVA")"
  if [ "$SYS_MAJ" -lt 17 ]; then
    usage_err "registered system java must be >= 17 (got major=$SYS_MAJ): $REC_SYS_JAVA"
  fi
  CUR_JAVA_SHA256="$(sha256_file "$REC_SYS_JAVA")"
  if [ -z "$REC_JAVA_SHA256" ] || [ "$CUR_JAVA_SHA256" != "$REC_JAVA_SHA256" ]; then
    usage_err "registered system java checksum mismatch (or missing) ($REC_SYS_JAVA); rerun install_toolchain.sh --use-system-java"
  fi
  if [ -z "$REC_LIBJVM_SHA256" ]; then
    usage_err "registered system libjvm checksum mismatch (missing) in $VERSIONS_FILE; rerun install_toolchain.sh --use-system-java"
  fi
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
    usage_err "registered system libjvm checksum mismatch (or missing); rerun install_toolchain.sh --use-system-java"
  fi
  JAVA_BIN="$REC_SYS_JAVA"
  JRE_STATUS="system-verified"
elif [ -n "$PREF_JAVA" ] && [ -n "$PREF_LIBJVM" ]; then
  CUR_JAVA_SHA256="$(sha256_file "$PREF_JAVA")"
  CUR_LIBJVM_SHA256="$(sha256_file "$PREF_LIBJVM")"
  if [ -z "$REC_JAVA_SHA256" ] || [ "$CUR_JAVA_SHA256" != "$REC_JAVA_SHA256" ]; then
    usage_err "installed JRE java binary checksum mismatch (or missing) at $PREF_JAVA; run: bash $SCRIPT_DIR/install_toolchain.sh"
  fi
  if [ -z "$REC_LIBJVM_SHA256" ] || [ "$CUR_LIBJVM_SHA256" != "$REC_LIBJVM_SHA256" ]; then
    usage_err "installed JRE libjvm checksum mismatch (or missing) at $PREF_LIBJVM; run: bash $SCRIPT_DIR/install_toolchain.sh"
  fi
  JAVA_BIN="$PREF_JAVA"
  JRE_STATUS="verified"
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
export CHECK_TLA_SUBJECT="$SUBJECT"
export CHECK_TLA_JSON_OUT="$JSON_OUT"

python3 - "${TARGETS[@]}" <<'PY'
import hashlib
import importlib.util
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

sys.dont_write_bytecode = True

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
SUBJECT = os.environ.get("CHECK_TLA_SUBJECT", "unspecified")
JSON_OUT = os.environ["CHECK_TLA_JSON_OUT"]
JSON_SET = os.environ.get("CHECK_TLA_JSON_SET", "0") == "1"


def _load_ce_helper():
    helper_path = os.path.join(os.path.realpath(SCRIPT_DIR), "ce_summary.py")
    if not os.path.isfile(helper_path) or os.path.islink(helper_path):
        return (None, "helper_missing")
    try:
        spec = importlib.util.spec_from_file_location("_tla_gate_ce_summary", helper_path)
        if spec is None or spec.loader is None:
            return (None, "helper_spec_failed")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        if not hasattr(mod, "summarize_counterexample"):
            return (None, "helper_api_missing")
        return (mod, "")
    except Exception as exc:
        return (None, "helper_load_error:%s" % type(exc).__name__)


_CE_HELPER, _CE_LOAD_ERR = _load_ce_helper()
_CE_BUDGET_BOX = [131072]
_CE_MAX_SINGLE_BYTES = 16384
_CE_MAX_TOTAL_BYTES = 131072
VIOLATION_SIGNAL_CODES = set([2107, 2108, 2110, 2112, 2114, 2116])


def _ce_encoded_size(summary, indent_level=0):
    if _CE_HELPER is not None and hasattr(_CE_HELPER, "summary_byte_size"):
        try:
            return int(_CE_HELPER.summary_byte_size(summary, indent_level=indent_level))
        except TypeError:
            pass
    raw = json.dumps(summary, indent=2, ensure_ascii=False)
    if indent_level > 0:
        pad = " " * indent_level
        lines = raw.splitlines()
        raw = "\n".join([lines[0]] + [pad + ln for ln in lines[1:]])
    return len(raw.encode("utf-8"))


def _make_ce_summary(ce_ctx, out_path="", budget_box=None, indent_level=6):
    if _CE_HELPER is None:
        return {
            "parse_status": "fallback_raw",
            "reason": _CE_LOAD_ERR or "helper_unavailable",
            "out_path": str(out_path or ""),
        }
    bbox = budget_box if budget_box is not None else _CE_BUDGET_BOX
    try:
        s = _CE_HELPER.summarize_counterexample(ce_ctx, out_path=out_path, remaining_budget=min(_CE_MAX_SINGLE_BYTES, bbox[0]))
        if isinstance(s, dict):
            sz = _ce_encoded_size(s, indent_level=indent_level)
            if s.get("parse_status") == "ok" and sz > _CE_MAX_SINGLE_BYTES:
                s = {"parse_status": "fallback_raw", "reason": "summary_size_exceeded:%d>%d" % (sz, _CE_MAX_SINGLE_BYTES), "out_path": str(out_path or "")}
                sz = _ce_encoded_size(s, indent_level=indent_level)
            if budget_box is not None and s.get("parse_status") == "ok":
                bbox[0] = max(0, bbox[0] - sz)
            return s
        return {"parse_status": "fallback_raw", "reason": "invalid_helper_return", "out_path": str(out_path or "")}
    except Exception as exc:
        return {
            "parse_status": "fallback_raw",
            "reason": "helper_call_error:%s" % type(exc).__name__,
            "out_path": str(out_path or ""),
        }


def enforce_ce_summary_budget(model_results, total_cap=_CE_MAX_TOTAL_BYTES):
    """Exact indent=2 accounting across EVERY counterexample_summary occurrence (main x2 + subruns + fallbacks).

    Prioritizes tlc_main summaries over witness/reach subruns; downgrades overflowed items to fallback_raw.
    Returns (used_bytes, kept_ok, downgraded).
    """
    fb_proto = lambda op: {"parse_status": "fallback_raw", "reason": "summary_budget_exceeded", "out_path": str(op or "")}

    main_items = []
    sub_items = []
    for mr in model_results:
        top_ce = mr.get("counterexample_summary")
        main_run_ref = None
        for rn in mr.get("runs", []):
            if "counterexample_summary" not in rn:
                continue
            if rn.get("stage") == "tlc_main" and main_run_ref is None:
                main_run_ref = rn
            else:
                sub_items.append((rn, rn["counterexample_summary"].get("out_path", rn.get("out_path", ""))))
        if top_ce is not None or main_run_ref is not None:
            op = (top_ce or main_run_ref["counterexample_summary"]).get("out_path", "")
            main_items.append((mr, main_run_ref, op))

    # Reserve exact byte sizes:
    # - ok items reserve the lightweight fallback size they can downgrade to
    # - already-fallback items reserve their ACTUAL serialized size (never underestimated)
    used = 0
    kept_ok = 0
    downgraded = 0
    omitted_sub = 0

    def _item_cost(obj, lvl):
        return _ce_encoded_size(obj, lvl) if obj is not None else 0

    main_reserve = []
    for mr, mrun, op in main_items:
        s_top = mr.get("counterexample_summary") if "counterexample_summary" in mr else None
        s_run = mrun["counterexample_summary"] if mrun is not None else None
        cur_s = s_top if s_top is not None else s_run
        if cur_s is not None and cur_s.get("parse_status") == "ok":
            fb = fb_proto(op)
            c = (_item_cost(fb, 6) if s_top is not None else 0) + (_item_cost(fb, 10) if s_run is not None else 0)
        else:
            c = (_item_cost(s_top, 6) if s_top is not None else 0) + (_item_cost(s_run, 10) if s_run is not None else 0)
        main_reserve.append(c)

    sub_reserve = []
    for rn, op in sub_items:
        s_obj = rn["counterexample_summary"]
        if s_obj.get("parse_status") == "ok":
            sub_reserve.append(_item_cost(fb_proto(op), 10))
        else:
            sub_reserve.append(_item_cost(s_obj, 10))

    reserved_total = sum(main_reserve) + sum(sub_reserve)

    # Pass 1: main runs (highest priority); enforce single-summary cap against MAX indent depth across placements.
    for idx, (mr, mrun, op) in enumerate(main_items):
        res_cost = main_reserve[idx]
        reserved_total -= res_cost
        s_top = mr.get("counterexample_summary") if "counterexample_summary" in mr else None
        s_run = mrun["counterexample_summary"] if mrun is not None else None
        s_obj = s_top if s_top is not None else s_run
        if s_obj is None:
            continue
        if s_obj.get("parse_status") == "ok":
            actual_cost = (_item_cost(s_top, 6) if s_top is not None else 0) + (_item_cost(s_run, 10) if s_run is not None else 0)
            max_single = max(_item_cost(s_top, 6) if s_top is not None else 0, _item_cost(s_run, 10) if s_run is not None else 0)
            if max_single <= _CE_MAX_SINGLE_BYTES and used + actual_cost + reserved_total <= total_cap:
                used += actual_cost
                kept_ok += 1
            else:
                fb = fb_proto(op)
                if s_top is not None:
                    mr["counterexample_summary"] = fb
                if s_run is not None:
                    mrun["counterexample_summary"] = dict(fb)
                used += res_cost
                downgraded += 1
        else:
            used += res_cost

    # Pass 2: subrun witness/reach summaries
    for idx, (rn, op) in enumerate(sub_items):
        res_cost = sub_reserve[idx]
        reserved_total -= res_cost
        s_obj = rn["counterexample_summary"]
        if s_obj.get("parse_status") == "ok":
            actual_cost = _item_cost(s_obj, 10)
            if actual_cost <= _CE_MAX_SINGLE_BYTES and used + actual_cost + reserved_total <= total_cap:
                used += actual_cost
                kept_ok += 1
            else:
                rn["counterexample_summary"] = fb_proto(op)
                used += _item_cost(rn["counterexample_summary"], 10)
                downgraded += 1
        else:
            used += res_cost

    # Pass 3: if even fallback objects push total over total_cap, drop subrun counterexample_summary
    # (preserving runs[*].out_path) largest-first until within budget.
    if used > total_cap:
        drop_cands = []
        for rn, _ in sub_items:
            if "counterexample_summary" in rn:
                drop_cands.append((_item_cost(rn["counterexample_summary"], 10), rn))
        drop_cands.sort(key=lambda x: x[0], reverse=True)
        for sz, rn in drop_cands:
            if used <= total_cap:
                break
            rn.pop("counterexample_summary", None)
            used = max(0, used - sz)
            omitted_sub += 1

    return (used, kept_ok, downgraded)


def _detect_main_violation_signal(main_res):
    if not isinstance(main_res, dict):
        return False
    return bool(main_res.get("has_violation_signal", False))


def _build_top_audit_summary(mode_str, eval_rc, model_results, jre_status_val=None, subject_val=None):
    jre_v = JRE_STATUS if jre_status_val is None else jre_status_val
    subj_v = SUBJECT if subject_val is None else subject_val
    total = len(model_results)
    passed = sum(1 for r in model_results if r.get("verdict") == "PASS")
    failed = sum(1 for r in model_results if r.get("verdict") == "FAIL")
    timed_out = sum(1 for r in model_results if r.get("verdict") == "TIMEOUT")
    explored = sum(1 for r in model_results if r.get("verdict") == "EXPLORED")
    all_passed = (mode_str == "formal" and total > 0 and passed == total)
    has_viol = (
        False
        if mode_str == "selftest"
        else any(((r.get("audit_summary") or {}).get("main_has_violation_signal") is True) for r in model_results)
    )
    all_mut_clean = (
        total > 0 and all(((r.get("audit_summary") or {}).get("main_mutation_clean") is True) for r in model_results)
    )
    eligible = (
        mode_str == "formal"
        and subj_v == "current_code"
        and eval_rc == 0
        and all_passed
        and jre_v == "verified"
        and (not has_viol)
        and all_mut_clean
    )
    return {
        "schema_version": 1,
        "mode": mode_str,
        "subject": subj_v,
        "run_id": RUN_ID,
        "evaluation_rc": eval_rc,
        "models_total": total,
        "models_passed": passed,
        "models_failed": failed,
        "models_timeout": timed_out,
        "models_explored": explored,
        "all_passed": all_passed,
        "has_violation_signal": has_viol,
        "eligible_for_formal_gate": eligible,
    }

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


def parse_tlc_tool_output(raw_text, rc, check_vacuous=True, include_ce_ctx=False):
    if len(raw_text.encode("utf-8", "replace")) > MAX_TLC_OUT_BYTES:
        return {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "output exceeded 50MB"}

    lines = raw_text.splitlines()
    stack = []
    frames = []
    in_sany = False
    saw_sany_start = False
    has_violation_signal = False

    for lineno, line in enumerate(lines, 1):
        m_start = re.match(r"^@!@!@STARTMSG (\d+):(\d+) @!@!@$", line)
        m_end = re.match(r"^@!@!@ENDMSG (\d+) @!@!@$", line)
        if m_start:
            code = int(m_start.group(1))
            cls = int(m_start.group(2))
            if code in VIOLATION_SIGNAL_CODES:
                has_violation_signal = True
            if code == 2219:
                in_sany = False
            stack.append({"code": code, "cls": cls, "start_line": lineno, "lines": []})
        elif m_end:
            code = int(m_end.group(1))
            if not stack or stack[-1]["code"] != code:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "mismatched ENDMSG %d at line %d" % (code, lineno), "has_violation_signal": has_violation_signal}
            fr = stack.pop()
            fr["text"] = "\n".join(fr["lines"])
            if "@!@!@" in fr["text"]:
                return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "protocol marker inside frame %d" % code, "has_violation_signal": has_violation_signal}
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
                        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "marker injection in SANY block", "has_violation_signal": has_violation_signal}
                else:
                    return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "non-whitespace outside frames at line %d" % lineno, "has_violation_signal": has_violation_signal}

    if stack:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "unclosed STARTMSG frame %d" % stack[-1]["code"], "has_violation_signal": has_violation_signal}
    if not frames:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "no -tool frames found", "has_violation_signal": has_violation_signal}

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

    has_violation_signal = has_violation_signal or any(fr["code"] in VIOLATION_SIGNAL_CODES for fr in frames)

    if rejected_warn_frames:
        return {
            "verdict": "FAIL", "reason": "TLC_WARNING_REJECTED",
            "distinct": distinct, "generated": generated, "depth": depth,
            "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0,
            "has_violation_signal": has_violation_signal,
        }

    if error_frames:
        for fr in error_frames:
            if fr["code"] in (2107, 2110):
                m = re.search(r"Invariant\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated", fr["text"])
                vname = m.group(1) if m else ""
                out_d = {
                    "verdict": "FAIL", "reason": "VIOLATION_INVARIANT",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": vname, "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                    "has_violation_signal": True,
                }
                if include_ce_ctx:
                    out_d["_ce_ctx"] = {"frames": frames, "rc": rc, "reason": "VIOLATION_INVARIANT", "violated_name": vname, "completed": True, "timed_out": False, "overflow": False}
                return out_d
            if fr["code"] == 2114:
                out_d = {
                    "verdict": "FAIL", "reason": "DEADLOCK",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": "DEADLOCK", "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                    "has_violation_signal": True,
                }
                if include_ce_ctx:
                    out_d["_ce_ctx"] = {"frames": frames, "rc": rc, "reason": "DEADLOCK", "violated_name": "DEADLOCK", "completed": True, "timed_out": False, "overflow": False}
                return out_d
            if fr["code"] == 2116:
                m = re.search(r"Temporal property\s+([A-Za-z_][A-Za-z0-9_]*)\s+was violated", fr["text"])
                vname = m.group(1) if m else ""
                out_d = {
                    "verdict": "FAIL", "reason": "VIOLATION_TEMPORAL",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": vname, "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                    "has_violation_signal": True,
                }
                if include_ce_ctx:
                    out_d["_ce_ctx"] = {"frames": frames, "rc": rc, "reason": "VIOLATION_TEMPORAL", "violated_name": vname, "completed": True, "timed_out": False, "overflow": False}
                return out_d
            if fr["code"] == 2112:
                m = re.search(r"Action property\s+([A-Za-z_][A-Za-z0-9_]*)\s+is violated", fr["text"])
                vname = m.group(1) if m else ""
                out_d = {
                    "verdict": "FAIL", "reason": "VIOLATION_TEMPORAL",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": vname, "has_2122": has_2122, "has_2218": has_2218,
                    "state_frame_count": state_frame_count,
                    "has_violation_signal": True,
                }
                if include_ce_ctx:
                    out_d["_ce_ctx"] = {"frames": frames, "rc": rc, "reason": "VIOLATION_TEMPORAL", "violated_name": vname, "completed": True, "timed_out": False, "overflow": False}
                return out_d
            if fr["code"] in CFG_ERROR_CODES:
                return {
                    "verdict": "FAIL", "reason": "ILLEGAL_CFG",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": "", "has_2122": False, "has_2218": False,
                    "state_frame_count": state_frame_count,
                    "has_violation_signal": has_violation_signal,
                }
            if fr["code"] == 3002:
                return {
                    "verdict": "FAIL", "reason": "SANY_ERROR",
                    "distinct": distinct, "generated": generated, "depth": depth,
                    "violated_name": "", "has_2122": False, "has_2218": False,
                    "state_frame_count": 0,
                    "has_violation_signal": has_violation_signal,
                }
        return {
            "verdict": "FAIL", "reason": "TLC_ERROR",
            "distinct": distinct, "generated": generated, "depth": depth,
            "violated_name": "", "has_2122": has_2122, "has_2218": has_2218,
            "state_frame_count": state_frame_count,
            "has_violation_signal": has_violation_signal,
        }

    if success_frames != 1 or rc != 0:
        return {"verdict": "FAIL", "reason": "OUTPUT_TAMPER", "detail": "missing 2193 or bad rc=%d" % rc, "has_violation_signal": has_violation_signal}

    return {
        "verdict": "PASS", "reason": "OK",
        "distinct": distinct, "generated": generated, "depth": depth,
        "violated_name": "", "has_2122": False, "has_2218": False,
        "state_frame_count": 0,
        "has_violation_signal": False,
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

    partial_viol_signal = any(fr["code"] in VIOLATION_SIGNAL_CODES for fr in frames) or any(fr["code"] in VIOLATION_SIGNAL_CODES for fr in stack)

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
            "has_violation_signal": partial_viol_signal,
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
    audit_state = {
        "main_stage": None,
        "main_completed": None,
        "declared_targets": [],
        "witnessed_targets": [],
        "unwitnessed_targets": [],
        "reach_declared": [],
        "reach_hit": [],
        "main_has_violation_signal": False,
        "main_mutation_clean": None,
        "main_ce_summary": None,
    }

    def make_res(
        verdict, reason, distinct=0, generated=0, depth=0, witness="NA", tw="0/0", uw="none",
        reach="NA", dl="on", tlc_rc=-1, detail="", runs=None, consts=None, progress_hint="",
        targets_declared=0, targets_declared_witnessed=0, targets_actually_caught=0,
        witness_caught_count=0, witness_total_count=0,
    ):
        rlist = runs if runs is not None else []
        res_obj = {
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
        if audit_state["main_ce_summary"] is not None:
            res_obj["counterexample_summary"] = audit_state["main_ce_summary"]
        res_obj["audit_summary"] = {
            "schema_version": 1,
            "subject": SUBJECT,
            "mode": "selftest" if SELFTEST_MODE else ("explore" if EXPLORE_MODE else "formal"),
            "model_index": target_idx,
            "sha256": bundle_sha,
            "main_stage": audit_state["main_stage"],
            "main_completed": audit_state["main_completed"],
            "declared_targets": list(audit_state["declared_targets"]),
            "witnessed_targets": list(audit_state["witnessed_targets"]),
            "unwitnessed_targets": list(audit_state["unwitnessed_targets"]),
            "reach_declared": list(audit_state["reach_declared"]),
            "reach_hit": list(audit_state["reach_hit"]),
            "main_has_violation_signal": bool(audit_state["main_has_violation_signal"]),
            "main_mutation_clean": audit_state["main_mutation_clean"],
        }
        return res_obj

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
    audit_state["declared_targets"] = list(cfg_info["invariants"]) + list(cfg_info["properties"])
    if "Mutation" in cfg_info["constants"]:
        audit_state["main_mutation_clean"] = (str(cfg_info["constants"]["Mutation"]).strip() == '"None"')
    else:
        audit_state["main_mutation_clean"] = True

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
    audit_state["unwitnessed_targets"] = list(gate_info["unwitnessed"])
    audit_state["reach_declared"] = list(gate_info["reaches"])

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
        ce_summary_obj = None
        if tlc_ov:
            parsed = {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "TLC output > 50MB", "distinct": 0, "generated": 0, "depth": 0, "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0}
        elif tlc_rc == 124 or (tlc_rc == 137 and tlc_el >= timeout_sec):
            timed_out = True
            parsed = evaluate_tlc_timeout_output(tlc_out, mod_name=mod_name, emit_stderr=True)
            if parsed.get("reason") in ("VIOLATION_INVARIANT", "VIOLATION_TEMPORAL", "DEADLOCK"):
                ce_summary_obj = {"parse_status": "fallback_raw", "reason": "timed_out", "out_path": tlc_log}
        elif tlc_rc == 137 or tlc_rc < 0:
            parsed = {"verdict": "FAIL", "reason": "TLC_ERROR", "detail": "external kill or signal rc=%d" % tlc_rc, "distinct": 0, "generated": 0, "depth": 0, "violated_name": "", "has_2122": False, "has_2218": False, "state_frame_count": 0}
        else:
            parsed = parse_tlc_tool_output(tlc_out, tlc_rc, check_vacuous=check_vacuous, include_ce_ctx=True)
            ce_ctx = parsed.pop("_ce_ctx", None)
            completed = (parsed.get("reason") != "OUTPUT_TAMPER")
            if ce_ctx is not None and parsed.get("reason") in ("VIOLATION_INVARIANT", "VIOLATION_TEMPORAL", "DEADLOCK"):
                ce_summary_obj = _make_ce_summary(ce_ctx, out_path=tlc_log, indent_level=(6 if stage == "tlc_main" else 10))

        parsed["stage"] = stage
        parsed["timed_out"] = timed_out
        parsed["completed"] = completed
        parsed["rc"] = tlc_rc
        parsed["out_path"] = tlc_log
        parsed["sany_ms"] = sany_ms
        parsed["tlc_ms"] = tlc_ms
        parsed["wall_ms"] = wall_ms
        run_entry = {
            "label": label, "stage": stage, "timed_out": timed_out, "completed": completed,
            "rc": tlc_rc, "reason": parsed["reason"],
            "out_path": tlc_log, "detail": parsed.get("detail", ""),
            "sany_ms": sany_ms, "tlc_ms": tlc_ms, "wall_ms": wall_ms,
        }
        if ce_summary_obj is not None:
            parsed["counterexample_summary"] = ce_summary_obj
            run_entry["counterexample_summary"] = ce_summary_obj
        runs_meta.append(run_entry)
        return parsed

    # Main run
    main_res = exec_tlc_run("main", cfg_text, stage="tlc_main")
    if "io_err" in main_res:
        return {"usage_err": main_res["io_err"]}
    audit_state["main_stage"] = main_res.get("stage")
    audit_state["main_completed"] = bool(main_res.get("completed", False))
    if main_res.get("stage") == "tlc_main":
        audit_state["main_has_violation_signal"] = _detect_main_violation_signal(main_res)
        if main_res.get("counterexample_summary") is not None:
            audit_state["main_ce_summary"] = main_res["counterexample_summary"]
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
        audit_state["witnessed_targets"] = sorted(actual_caught_targets)

    final_tw = "%d/%d" % (len(actual_caught_targets), n_declared_targets)
    audit_state["witnessed_targets"] = sorted(actual_caught_targets)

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
            audit_state["reach_hit"].append(pred)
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


def run_v12_internal_checks():
    """Run v1.2 audit_summary and counterexample_summary regression checks (independent of original 104 count)."""
    checks = []

    def record(name, ok, detail=""):
        checks.append((name, ok, detail))
        print("SELFTEST_V12 %s match=%s%s" % (name, ok, (" detail=" + detail) if (not ok and detail) else ""))

    tmp_root = os.path.join(WORK_TMP, "v12_checks_" + uuid.uuid4().hex[:6])
    os.makedirs(tmp_root, exist_ok=True)
    script_sh = os.path.join(SCRIPT_DIR, "check_tla.sh")
    lease_tla = os.path.join(SKILL_ROOT, "examples", "lease_lock", "LeaseLock.tla")
    exec_tla = os.path.join(SKILL_ROOT, "examples", "executor_shutdown", "ExecutorShutdown.tla")

    # 1) audit_summary: formal current_code PASS => eligible_for_formal_gate True; proposed_fix/design_spec/unspecified/explore => False
    try:
        ev = os.path.join(tmp_root, "as_ev")
        ok_as = True
        bad_as = []
        exp_formal_elig = (JRE_STATUS == "verified")
        for label, extra_args, exp_rc, exp_mode, exp_subj, exp_elig, exp_all_p in (
            ("formal_current", ["--subject", "current_code"], 0, "formal", "current_code", exp_formal_elig, True),
            ("formal_proposed", ["--subject", "proposed_fix"], 0, "formal", "proposed_fix", False, True),
            ("formal_design", ["--subject", "design_spec"], 0, "formal", "design_spec", False, True),
            ("formal_unspec", [], 0, "formal", "unspecified", False, True),
            ("explore_current", ["--explore", "--subject", "current_code"], 4, "explore", "current_code", False, False),
        ):
            jp = os.path.join(tmp_root, "as_%s.json" % label)
            cp = subprocess.run(
                ["bash", script_sh] + extra_args + ["--json", jp, "--out-dir", ev, lease_tla],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
            )
            if cp.returncode != exp_rc:
                ok_as = False
                bad_as.append((label, "rc", cp.returncode, exp_rc))
                continue
            data = json.load(open(jp, "r", encoding="utf-8"))
            asum = data.get("audit_summary", {})
            if (
                asum.get("schema_version") != 1
                or asum.get("mode") != exp_mode
                or asum.get("subject") != exp_subj
                or asum.get("evaluation_rc") != exp_rc
                or asum.get("eligible_for_formal_gate") is not exp_elig
                or asum.get("all_passed") is not exp_all_p
                or asum.get("has_violation_signal") is not False
            ):
                ok_as = False
                bad_as.append((label, "asum", asum))
            if data.get("results"):
                mr = data["results"][0]
                mas = mr.get("audit_summary", {})
                if mas.get("main_mutation_clean") is not True or mas.get("main_has_violation_signal") is not False:
                    ok_as = False
                    bad_as.append((label, "model_asum", mas))
                if "counterexample_summary" in mr:
                    ok_as = False
                    bad_as.append((label, "unexpected_model_ce", True))
        record("v12_audit_summary_modes_and_subjects", ok_as, str(bad_as))
    except Exception as exc:
        record("v12_audit_summary_modes_and_subjects", False, str(exc))

    # 2) --subject invalid / duplicate / empty => rc=2
    try:
        bad_subj_cases = [
            ["--subject", "bogus"],
            ["--subject", "current_code", "--subject", "proposed_fix"],
            ["--subject="],
            ["--subject=bad"],
        ]
        ok_bs = True
        bad_bs = []
        for idx, args in enumerate(bad_subj_cases):
            cp = subprocess.run(
                ["bash", script_sh] + args + [lease_tla],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
            )
            if cp.returncode != 2:
                ok_bs = False
                bad_bs.append((idx, args, cp.returncode))
        record("v12_subject_invalid_and_duplicate_rc2", ok_bs, str(bad_bs))
    except Exception as exc:
        record("v12_subject_invalid_and_duplicate_rc2", False, str(exc))

    # 3) explore without .gate & Mutation != "None" => main_mutation_clean False & eligible False
    try:
        mut_dir = os.path.join(tmp_root, "exp_mut")
        os.makedirs(mut_dir, exist_ok=True)
        mut_tla = os.path.join(mut_dir, "ExpMut.tla")
        mut_cfg = os.path.join(mut_dir, "ExpMut.cfg")
        with open(mut_tla, "w", encoding="utf-8") as f:
            f.write(
                "---- MODULE ExpMut ----\nEXTENDS Naturals\nCONSTANT Mutation\nVARIABLE x\n"
                "Init == x = 0\nNext == x' = IF Mutation = \"Bug\" THEN (x + 1) % 3 ELSE (x + 1) % 2\n"
                "Inv == x \\in {0, 1, 2}\n====\n"
            )
        with open(mut_cfg, "w", encoding="utf-8") as f:
            f.write("INIT Init\nNEXT Next\nCONSTANT Mutation = \"Bug\"\nINVARIANT Inv\n")
        jp = os.path.join(tmp_root, "exp_mut.json")
        cp = subprocess.run(
            ["bash", script_sh, "--explore", "--subject", "current_code", "--json", jp, "--out-dir", os.path.join(tmp_root, "ev_mut"), mut_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        d_mut = json.load(open(jp, "r", encoding="utf-8"))
        mas = d_mut["results"][0]["audit_summary"]
        asum = d_mut["audit_summary"]
        ok_mut = (
            cp.returncode == 4
            and mas.get("main_mutation_clean") is False
            and asum.get("eligible_for_formal_gate") is False
        )
        record("v12_explore_no_gate_experimental_mutation_not_clean", ok_mut, "rc=%d mas=%s asum=%s" % (cp.returncode, mas, asum))
    except Exception as exc:
        record("v12_explore_no_gate_experimental_mutation_not_clean", False, str(exc))

    # 4) All 4 JRE statuses in _build_top_audit_summary (only "verified" eligible) + FAIL/TIMEOUT/selftest isolation
    try:
        clean_pass = [{"verdict": "PASS", "audit_summary": {"main_has_violation_signal": False, "main_mutation_clean": True}}]
        ok_jre = True
        for js, exp_e in (("verified", True), ("system-verified", False), ("system-unverified", False), ("unverified", False)):
            s = _build_top_audit_summary("formal", 0, clean_pass, jre_status_val=js, subject_val="current_code")
            if s["eligible_for_formal_gate"] is not exp_e:
                ok_jre = False
        # Mixed FAIL + TIMEOUT counts mutually exclusive; selftest never sets has_violation_signal
        mixed = [
            {"verdict": "PASS", "audit_summary": {"main_has_violation_signal": False, "main_mutation_clean": True}},
            {"verdict": "FAIL", "audit_summary": {"main_has_violation_signal": True, "main_mutation_clean": True}},
            {"verdict": "TIMEOUT", "audit_summary": {"main_has_violation_signal": False, "main_mutation_clean": True}},
        ]
        sm = _build_top_audit_summary("formal", 1, mixed, jre_status_val="verified", subject_val="current_code")
        ss = _build_top_audit_summary("selftest", 0, mixed, jre_status_val="verified", subject_val="current_code")
        ok_mix = (
            sm["models_total"] == 3 and sm["models_passed"] == 1 and sm["models_failed"] == 1 and sm["models_timeout"] == 1
            and sm["models_explored"] == 0 and sm["all_passed"] is False and sm["has_violation_signal"] is True
            and sm["eligible_for_formal_gate"] is False
            and ss["has_violation_signal"] is False and ss["eligible_for_formal_gate"] is False and ss["all_passed"] is False
        )
        record("v12_audit_summary_jre_statuses_and_counts", ok_jre and ok_mix, "ok_jre=%s ok_mix=%s" % (ok_jre, ok_mix))
    except Exception as exc:
        record("v12_audit_summary_jre_statuses_and_counts", False, str(exc))

    # 5) Main violation vs witness subrun isolation + real deadlock summary promoted to model top level
    try:
        dl_tla = os.path.join(SKILL_ROOT, "fixtures", "fail_deadlock", "fail_deadlock.tla")
        jp = os.path.join(tmp_root, "dl.json")
        cp = subprocess.run(
            ["bash", script_sh, "--subject", "current_code", "--json", jp, "--out-dir", os.path.join(tmp_root, "ev_dl"), dl_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        d_dl = json.load(open(jp, "r", encoding="utf-8"))
        mr = d_dl["results"][0]
        ce = mr.get("counterexample_summary", {})
        ok_dl = (
            cp.returncode == 1
            and d_dl["audit_summary"]["has_violation_signal"] is True
            and d_dl["audit_summary"]["eligible_for_formal_gate"] is False
            and ce.get("parse_status") == "ok"
            and ce.get("violation_kind") == "DEADLOCK"
            and ce.get("target") == "DEADLOCK"
            and ce.get("step_count") == 2
        )
        record("v12_main_deadlock_ce_summary_promoted", ok_dl, "rc=%d ce=%s" % (cp.returncode, ce))
    except Exception as exc:
        record("v12_main_deadlock_ce_summary_promoted", False, str(exc))

    # 6) counterexample_summary edge cases: multi-line values + '=' inside quotes, truncated/missing tail,
    #    >20 states head-10/tail-10 with true-predecessor diff across gap, ABBA synthetic deadlock, missing helper fallback
    try:
        # 6a) multi-line record + '=' in quotes
        ml_raw = (
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2110:1 @!@!@\nInvariant Safe is violated.\n@!@!@ENDMSG 2110 @!@!@\n"
            "@!@!@STARTMSG 2121:1 @!@!@\nThe behavior up to this point is:\n@!@!@ENDMSG 2121 @!@!@\n"
            "@!@!@STARTMSG 2217:4 @!@!@\n1: <Initial predicate>\n"
            "/\\ rec = [a |-> 1,\n         b |-> \"x=y\"]\n"
            "/\\ s = {1, 2}\n"
            "@!@!@ENDMSG 2217 @!@!@\n"
            "@!@!@STARTMSG 2217:4 @!@!@\n2: <Step(\"A=1\") line 10, col 1 to line 12, col 9 of module Demo>\n"
            "/\\ rec = [a |-> 2,\n         b |-> \"x=z\"]\n"
            "/\\ s = {1, 2}\n"
            "@!@!@ENDMSG 2217 @!@!@\n"
            "@!@!@STARTMSG 2186:0 @!@!@\nFinished in 10ms\n@!@!@ENDMSG 2186 @!@!@\n"
        )
        p_ml = parse_tlc_tool_output(ml_raw, 12, check_vacuous=False, include_ce_ctx=True)
        ce_ml = _make_ce_summary(p_ml["_ce_ctx"], out_path="ml.out", budget_box=[131072])
        ok_ml = (
            ce_ml.get("parse_status") == "ok"
            and ce_ml.get("step_count") == 2
            and ce_ml["steps"][1]["action"] == 'Step("A=1")'
            and ce_ml["steps"][1]["changed_vars"] == ["rec"]
            and '"x=z"' in ce_ml["steps"][1]["changes"]["rec"]["to"]
        )

        # 6b) 25-state trace => head 10 + tail 10, omitted_range=[11,15], step 16 diff against true predecessor step 15
        parts = [
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n",
            "@!@!@STARTMSG 2110:1 @!@!@\nInvariant Safe is violated.\n@!@!@ENDMSG 2110 @!@!@\n",
            "@!@!@STARTMSG 2121:1 @!@!@\nThe behavior up to this point is:\n@!@!@ENDMSG 2121 @!@!@\n",
        ]
        for k in range(1, 26):
            hdr = "Initial predicate" if k == 1 else "Inc line 5, col 1 to line 5, col 9 of module Long"
            parts.append("@!@!@STARTMSG 2217:4 @!@!@\n%d: <%s>\n/\\ x = %d\n/\\ y = %d\n@!@!@ENDMSG 2217 @!@!@\n" % (k, hdr, k, 1 if k >= 16 else 0))
        parts.append("@!@!@STARTMSG 2186:0 @!@!@\nFinished in 20ms\n@!@!@ENDMSG 2186 @!@!@\n")
        p_long = parse_tlc_tool_output("".join(parts), 12, check_vacuous=False, include_ce_ctx=True)
        ce_long = _make_ce_summary(p_long["_ce_ctx"], out_path="long.out", budget_box=[131072])
        s16 = [st for st in ce_long.get("steps", []) if st["step_index"] == 16]
        ok_long = (
            ce_long.get("parse_status") == "ok"
            and ce_long.get("step_count") == 25
            and ce_long.get("truncated") is True
            and ce_long.get("omitted_range") == [11, 15]
            and len(ce_long.get("steps", [])) == 20
            and len(s16) == 1
            and s16[0]["changes"]["x"] == {"from": "15", "to": "16"}
            and s16[0]["changes"]["y"] == {"from": "0", "to": "1"}
        )

        # 6c) Missing tail frame 2186 => fallback_raw
        ce_notail = _CE_HELPER.summarize_counterexample(
            {"frames": [f for f in p_ml["_ce_ctx"]["frames"] if f["code"] != 2186], "rc": 12, "reason": "VIOLATION_INVARIANT", "violated_name": "Safe"},
            out_path="notail.out",
        )
        ok_notail = (ce_notail.get("parse_status") == "fallback_raw")

        # 6d) Real two-lock ABBA reverse-order deadlock model executed by TLC (tlc_rc=11)
        abba_dir = os.path.join(tmp_root, "real_abba")
        os.makedirs(abba_dir, exist_ok=True)
        abba_tla = os.path.join(abba_dir, "RealABBA.tla")
        abba_cfg = os.path.join(abba_dir, "RealABBA.cfg")
        with open(abba_tla, "w", encoding="utf-8") as f:
            f.write(
                "---- MODULE RealABBA ----\n"
                "VARIABLE l1, l2, pc1, pc2\n"
                "vars == <<l1, l2, pc1, pc2>>\n"
                "Init == l1 = \"None\" /\\ l2 = \"None\" /\\ pc1 = \"idle\" /\\ pc2 = \"idle\"\n"
                "T1Lock1 == pc1 = \"idle\" /\\ l1 = \"None\" /\\ l1' = \"T1\" /\\ pc1' = \"wait_l2\" /\\ UNCHANGED <<l2, pc2>>\n"
                "T1Lock2 == pc1 = \"wait_l2\" /\\ l2 = \"None\" /\\ l2' = \"T1\" /\\ pc1' = \"done\" /\\ UNCHANGED <<l1, pc2>>\n"
                "T2Lock2 == pc2 = \"idle\" /\\ l2 = \"None\" /\\ l2' = \"T2\" /\\ pc2' = \"wait_l1\" /\\ UNCHANGED <<l1, pc1>>\n"
                "T2Lock1 == pc2 = \"wait_l1\" /\\ l1 = \"None\" /\\ l1' = \"T2\" /\\ pc2' = \"done\" /\\ UNCHANGED <<l2, pc1>>\n"
                "T1Rel == pc1 = \"done\" /\\ l1' = \"None\" /\\ l2' = \"None\" /\\ pc1' = \"idle\" /\\ UNCHANGED pc2\n"
                "T2Rel == pc2 = \"done\" /\\ l1' = \"None\" /\\ l2' = \"None\" /\\ pc2' = \"idle\" /\\ UNCHANGED pc1\n"
                "Next == T1Lock1 \\/ T1Lock2 \\/ T2Lock2 \\/ T2Lock1 \\/ T1Rel \\/ T2Rel\n"
                "NoBothDone == ~(pc1 = \"done\" /\\ pc2 = \"done\")\n"
                "====\n"
            )
        with open(abba_cfg, "w", encoding="utf-8") as f:
            f.write("INIT Init\nNEXT Next\nINVARIANT NoBothDone\nCHECK_DEADLOCK TRUE\n")
        abba_jp = os.path.join(tmp_root, "real_abba.json")
        cp_abba = subprocess.run(
            ["bash", script_sh, "--explore", "--subject", "current_code", "--json", abba_jp, "--out-dir", os.path.join(tmp_root, "ev_abba"), abba_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        d_abba = json.load(open(abba_jp, "r", encoding="utf-8"))
        mr_abba = d_abba["results"][0]
        ce_abba = mr_abba.get("counterexample_summary", {})
        ok_abba = (
            cp_abba.returncode == 1
            and mr_abba.get("verdict") == "FAIL"
            and mr_abba.get("reason") == "DEADLOCK"
            and mr_abba.get("tlc_rc") == 11
            and ce_abba.get("parse_status") == "ok"
            and ce_abba.get("violation_kind") == "DEADLOCK"
            and ce_abba.get("step_count") >= 3
            and (
                ("pc1" in ce_abba["steps"][-1]["changed_vars"] and "l1" in ce_abba["steps"][-1]["changed_vars"] and ce_abba["steps"][-1]["changes"]["pc1"]["to"] == '"wait_l2"')
                or ("pc2" in ce_abba["steps"][-1]["changed_vars"] and "l2" in ce_abba["steps"][-1]["changed_vars"] and ce_abba["steps"][-1]["changes"]["pc2"]["to"] == '"wait_l1"')
            )
        )

        # 6e) Full evaluate_model comparison: missing helper AND raising helper preserve verdict/reason/RESULT/tlc_rc
        orig_helper = globals()["_CE_HELPER"]
        saved_exp_6e = globals()["EXPLORE_MODE"]
        globals()["EXPLORE_MODE"] = True
        try:
            r_ref = evaluate_model(abba_tla, 30, 2, True, target_idx=71)
            class _BoomHelper:
                @staticmethod
                def summarize_counterexample(*args, **kwargs):
                    raise RuntimeError("boom")
                @staticmethod
                def summary_byte_size(s, indent_level=0):
                    return len(json.dumps(s, indent=2, ensure_ascii=False).encode("utf-8"))
            globals()["_CE_HELPER"] = None
            try:
                r_miss = evaluate_model(abba_tla, 30, 2, True, target_idx=72)
            finally:
                globals()["_CE_HELPER"] = orig_helper
            globals()["_CE_HELPER"] = _BoomHelper
            try:
                r_boom = evaluate_model(abba_tla, 30, 2, True, target_idx=73)
            finally:
                globals()["_CE_HELPER"] = orig_helper
        finally:
            globals()["EXPLORE_MODE"] = saved_exp_6e
        ok_miss = (
            r_ref.get("reason") == "DEADLOCK"
            and format_result_line(r_miss) == format_result_line(r_ref)
            and format_result_line(r_boom) == format_result_line(r_ref)
            and r_miss.get("counterexample_summary", {}).get("parse_status") == "fallback_raw"
            and r_boom.get("counterexample_summary", {}).get("parse_status") == "fallback_raw"
        )

        # 6f) Real LeaseLock witness_2 (IgnoreTokenCheck) and ExecutorShutdown witness_2 (SecondShutdownRaces)
        exec_jp = os.path.join(tmp_root, "exec_w.json")
        cp_ex = subprocess.run(
            ["bash", script_sh, "--subject", "current_code", "--json", exec_jp, "--out-dir", os.path.join(tmp_root, "ev_ex"), exec_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
        )
        d_ex = json.load(open(exec_jp, "r", encoding="utf-8"))
        w3_runs = [rn for rn in d_ex["results"][0]["runs"] if rn.get("label") == "witness_3"]
        w2_runs = [rn for rn in d_ex["results"][0]["runs"] if rn.get("label") == "witness_2"]
        ok_ex_w = (
            cp_ex.returncode == 0
            and len(w3_runs) == 1 and w3_runs[0].get("counterexample_summary", {}).get("stuttering") is True
            and len(w2_runs) == 1 and w2_runs[0].get("counterexample_summary", {}).get("parse_status") == "ok"
            and w2_runs[0].get("counterexample_summary", {}).get("target") == "ShutdownReturnsAfterCancel"
        )

        ok_ce = ok_ml and ok_long and ok_notail and ok_abba and ok_miss and ok_ex_w
        record("v12_ce_summary_edge_cases", ok_ce, "ml=%s long=%s notail=%s abba=%s miss=%s ex_w=%s" % (ok_ml, ok_long, ok_notail, ok_abba, ok_miss, ok_ex_w))
    except Exception as exc:
        record("v12_ce_summary_edge_cases", False, str(exc))

    # 7) R3-B1: True step-2 publish failure executed in an ISOLATED child process with its own OUT_DIR
    #    (NEVER writes to outer selftest RUN_OUT_DIR!). Asserts child exits rc=2 via real main() branch,
    #    child authoritative check_tla.json has evaluation_rc=0, and old fixed copy SHA-256 is untouched.
    try:
        iso_ev_root = os.path.join(tmp_root, "step2_iso_ev")
        os.makedirs(iso_ev_root, exist_ok=True)
        fixed_p = os.path.join(tmp_root, "step2_fixed.json")
        old_bytes = json.dumps({"tool": "check_tla.sh", "run_id": "OLD_RUN", "marker": "preserve"}, indent=2).encode("utf-8") + b"\n"
        with open(fixed_p, "wb") as f:
            f.write(old_bytes)
        old_sha = hashlib.sha256(old_bytes).hexdigest()
        outer_auth_p = os.path.join(RUN_OUT_DIR, "check_tla.json")
        outer_existed_before = os.path.exists(outer_auth_p)

        # Extract exact Python body from check_tla.sh and run it in a child process with step-2 failure injected
        raw_sh = open(script_sh, "r", encoding="utf-8").read()
        marker = "python3 - \"${TARGETS[@]}\" <<'PY'\n"
        p_start = raw_sh.index(marker) + len(marker)
        p_end = raw_sh.rindex("\nPY")
        py_body = raw_sh[p_start:p_end]
        driver_code = (
            "import os, sys, json\n"
            "ns = {'__name__': '_child_check', '__file__': sys.argv[1]}\n"
            "code = open(sys.argv[2], 'r', encoding='utf-8').read()\n"
            "exec(compile(code, sys.argv[1], 'exec'), ns)\n"
            "fixed_target = os.path.abspath(sys.argv[3])\n"
            "orig_atomic = ns['write_json_atomic']\n"
            "def _fail_step2(path, payload):\n"
            "    if os.path.abspath(path) == fixed_target:\n"
            "        raise OSError(28, 'simulated step-2 write failure', path)\n"
            "    return orig_atomic(path, payload)\n"
            "ns['write_json_atomic'] = _fail_step2\n"
            "sys.argv = [sys.argv[1], sys.argv[4]]\n"
            "ns['main']()\n"
        )
        body_f = os.path.join(tmp_root, "child_body.py")
        with open(body_f, "w", encoding="utf-8") as f:
            f.write(py_body)
        child_env = dict(os.environ)
        child_env["CHECK_TLA_OUT_DIR"] = iso_ev_root
        child_env["CHECK_TLA_JSON_OUT"] = fixed_p
        child_env["CHECK_TLA_JSON_SET"] = "1"
        child_env["CHECK_TLA_SELFTEST"] = "0"
        child_env["CHECK_TLA_EXPLORE"] = "0"
        child_env["CHECK_TLA_SUBJECT"] = "current_code"
        child_env["CHECK_TLA_EVIDENCE_AUTO"] = "0"
        cp_child = subprocess.run(
            ["python3", "-B", "-c", driver_code, script_sh, body_f, fixed_p, lease_tla],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, env=child_env,
        )
        child_auths = []
        for root_d, _, files_d in os.walk(iso_ev_root):
            if "check_tla.json" in files_d:
                child_auths.append(os.path.join(root_d, "check_tla.json"))
        auth_d = json.load(open(child_auths[0], "r", encoding="utf-8")) if len(child_auths) == 1 else {}
        new_sha = hashlib.sha256(open(fixed_p, "rb").read()).hexdigest()
        outer_untouched = (os.path.exists(outer_auth_p) == outer_existed_before)
        ok_pub = (
            cp_child.returncode == 2
            and len(child_auths) == 1
            and auth_d.get("audit_summary", {}).get("evaluation_rc") == 0
            and auth_d.get("audit_summary", {}).get("models_total") == 1
            and new_sha == old_sha
            and outer_untouched
        )
        record(
            "v12_publish_step2_fail_cli_rc2", ok_pub,
            "child_rc=%d n_auth=%d eval_rc=%s old_eq=%s outer_untouched=%s" % (
                cp_child.returncode, len(child_auths), auth_d.get("audit_summary", {}).get("evaluation_rc"), new_sha == old_sha, outer_untouched
            ),
        )
    except Exception as exc:
        record("v12_publish_step2_fail_cli_rc2", False, str(exc))

    # 8) B2 strict frame ordering, cls=4, safety trace rejecting 2122/2218, balanced quotes/brackets
    try:
        base_frames = [
            {"code": 2185, "cls": 0, "start_line": 1, "text": "Starting..."},
            {"code": 2110, "cls": 1, "start_line": 2, "text": "Invariant Safe is violated."},
            {"code": 2121, "cls": 1, "start_line": 3, "text": "The behavior up to this point is:"},
            {"code": 2217, "cls": 4, "start_line": 4, "text": "1: <Initial predicate>\n/\\ inflight = {}"},
            {"code": 2217, "cls": 4, "start_line": 8, "text": "2: <Step line 1, col 1 to line 2, col 2 of module T>\n/\\ inflight = {1}"},
            {"code": 2186, "cls": 0, "start_line": 12, "text": "Finished in 1ms"},
        ]
        def _b2_fb(frames, rc=12, rsn="VIOLATION_INVARIANT", tgt="Safe"):
            res = _CE_HELPER.summarize_counterexample({"frames": frames, "rc": rc, "reason": rsn, "violated_name": tgt}, out_path="b2.out")
            return res.get("parse_status") == "fallback_raw"

        c_bad_cls = [dict(f, cls=0) if f["start_line"] == 4 else dict(f) for f in base_frames]
        c_early_2186 = [base_frames[0], base_frames[1], base_frames[2], base_frames[5], base_frames[3], base_frames[4]]
        c_inv_stutter = base_frames[:5] + [{"code": 2218, "cls": 4, "start_line": 11, "text": "3: Stuttering"}, base_frames[5]]
        c_unclosed_brace = [dict(f, text="1: <Initial predicate>\n/\\ inflight = {") if f["start_line"] == 4 else dict(f) for f in base_frames]
        c_no_2186 = [f for f in base_frames if f["code"] != 2186]
        temp_frames = [
            {"code": 2185, "cls": 0, "start_line": 1, "text": "Starting..."},
            {"code": 2116, "cls": 1, "start_line": 2, "text": "Temporal property Live was violated."},
            {"code": 2264, "cls": 1, "start_line": 3, "text": "CE:"},
            {"code": 2217, "cls": 4, "start_line": 4, "text": "1: <Initial predicate>\n/\\ x = 0"},
            {"code": 2122, "cls": 0, "start_line": 8, "text": "1: Back to state: <Initial predicate>"},
            {"code": 2186, "cls": 0, "start_line": 12, "text": "Finished in 1ms"},
        ]
        c_stutter_bad_cls = [dict(f, code=2218, text="2: Stuttering") if f["code"] == 2122 else dict(f) for f in temp_frames]
        c_state_after_term = temp_frames[:4] + [
            {"code": 2122, "cls": 4, "start_line": 8, "text": "1: Back to state: <Initial predicate>"},
            {"code": 2217, "cls": 4, "start_line": 10, "text": "2: <Step line 1, col 1 to line 2, col 2 of module T>\n/\\ x = 1"},
            temp_frames[5],
        ]
        b2_map = {
            "2217_cls0": _b2_fb(c_bad_cls),
            "2186_early": _b2_fb(c_early_2186),
            "inv_2218": _b2_fb(c_inv_stutter),
            "unclosed_brace": _b2_fb(c_unclosed_brace),
            "no_2186": _b2_fb(c_no_2186),
            "2122_bad_cls": _b2_fb(temp_frames, rc=13, rsn="VIOLATION_TEMPORAL", tgt="Live"),
            "2218_bad_cls": _b2_fb(c_stutter_bad_cls, rc=13, rsn="VIOLATION_TEMPORAL", tgt="Live"),
            "state_after_term": _b2_fb(c_state_after_term, rc=13, rsn="VIOLATION_TEMPORAL", tgt="Live"),
        }
        record("v12_b2_strict_ce_frame_validation", all(b2_map.values()), str(b2_map))
    except Exception as exc:
        record("v12_b2_strict_ce_frame_validation", False, str(exc))

    # 9) R3-M1 exact indent=2 byte budget measured INDEPENDENTLY via json.dumps + JSONDecoder.raw_decode
    try:
        def _measure_ce_bytes_independent(rows):
            txt = json.dumps({"results": rows}, indent=2, ensure_ascii=False)
            dec = json.JSONDecoder()
            total_b = 0
            max_single_b = 0
            pos = 0
            key_tok = '"counterexample_summary": '
            while True:
                idx = txt.find(key_tok, pos)
                if idx < 0:
                    break
                val_start = idx + len(key_tok)
                # Include line indentation up to the closing brace for accurate nested byte count
                obj, val_end = dec.raw_decode(txt, val_start)
                line_start = txt.rfind("\n", 0, idx)
                indent_len = idx - (line_start + 1)
                raw_slice = txt[val_start:val_end]
                sz = len(raw_slice.encode("utf-8"))
                total_b += sz
                if sz > max_single_b:
                    max_single_b = sz
                pos = val_end
            return (total_b, max_single_b)

        # 9a) 27 vars x 441 chars (model-level ~15771B <= 16384B, deep runs[*] copy ~16407B > 16384B) => MUST downgrade!
        v27_assigns = "\n".join("/\\ v%02d = \"%s\"" % (i, "a" * 441) for i in range(27))
        v27_raw = (
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2107:1 @!@!@\nInvariant Safe is violated by the initial state:\n" + v27_assigns + "\n@!@!@ENDMSG 2107 @!@!@\n"
            "@!@!@STARTMSG 2186:0 @!@!@\nFinished in 1ms\n@!@!@ENDMSG 2186 @!@!@\n"
        )
        p_v27 = parse_tlc_tool_output(v27_raw, 12, check_vacuous=False, include_ce_ctx=True)
        sm_v27 = _make_ce_summary(p_v27["_ce_ctx"], out_path="model/run/tlc.out", indent_level=6)
        row_v27 = [{"counterexample_summary": dict(sm_v27), "runs": [{"stage": "tlc_main", "out_path": "model/run/tlc.out", "counterexample_summary": dict(sm_v27)}]}]
        enforce_ce_summary_budget(row_v27)
        _, v27_max = _measure_ce_bytes_independent(row_v27)
        ok_v27 = (row_v27[0]["counterexample_summary"].get("parse_status") == "fallback_raw" and v27_max <= _CE_MAX_SINGLE_BYTES)

        # 9b) 9 subrun ok summaries (26 vars x 376 chars) + 25 existing long fallback summaries (26 vars x 507 chars)
        v26_assigns = "\n".join("/\\ v%02d = \"%s\"" % (i, "a" * 376) for i in range(26))
        v26_raw = (
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2107:1 @!@!@\nInvariant Safe is violated by the initial state:\n" + v26_assigns + "\n@!@!@ENDMSG 2107 @!@!@\n"
            "@!@!@STARTMSG 2186:0 @!@!@\nFinished in 1ms\n@!@!@ENDMSG 2186 @!@!@\n"
        )
        p_v26 = parse_tlc_tool_output(v26_raw, 12, check_vacuous=False, include_ce_ctx=True)
        runs_mix = []
        for idx_ok in range(9):
            sm_ok = _make_ce_summary(p_v26["_ce_ctx"], out_path="model/run/tlc.out", indent_level=10)
            runs_mix.append({"stage": "tlc_witness", "out_path": "model/run/tlc.out", "counterexample_summary": dict(sm_ok)})
        for idx_fb in range(25):
            runs_mix.append({
                "stage": "tlc_witness",
                "out_path": "model/run/tlc.out",
                "counterexample_summary": {"parse_status": "fallback_raw", "reason": "x" * 507, "out_path": "model/run/tlc.out"},
            })
        rows_mix = [{"runs": runs_mix}]
        enforce_ce_summary_budget(rows_mix)
        ind_tot, ind_max = _measure_ce_bytes_independent(rows_mix)
        ok_mix_cap = (ind_tot <= _CE_MAX_TOTAL_BYTES and ind_max <= _CE_MAX_SINGLE_BYTES)
        record("v12_m1_exact_indent2_ce_budget", ok_v27 and ok_mix_cap, "v27=%s v27_max=%d ind_tot=%d ind_max=%d" % (ok_v27, v27_max, ind_tot, ind_max))
    except Exception as exc:
        record("v12_m1_exact_indent2_ce_budget", False, str(exc))

    # 10) R3-M2 structured has_violation_signal survives warning precedence (2149:3 + 2110:1),
    #     closed/unclosed 2108, AND ordinary parse_tlc_tool_output unclosed 2108/2110 (OUTPUT_TAMPER)
    try:
        mix_raw = (
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2149:3 @!@!@\nWarning...\n@!@!@ENDMSG 2149 @!@!@\n"
            "@!@!@STARTMSG 2110:1 @!@!@\nInvariant Safe is violated.\n@!@!@ENDMSG 2110 @!@!@\n"
            "@!@!@STARTMSG 2186:0 @!@!@\nFinished in 1ms\n@!@!@ENDMSG 2186 @!@!@\n"
        )
        p_mix = parse_tlc_tool_output(mix_raw, 12, check_vacuous=False)
        c2108_raw = (
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2108:1 @!@!@\nInvariant InitSafe is violated by initial state:\nx = 1\n@!@!@ENDMSG 2108 @!@!@\n"
            "@!@!@STARTMSG 2186:0 @!@!@\nFinished in 1ms\n@!@!@ENDMSG 2186 @!@!@\n"
        )
        p_2108 = parse_tlc_tool_output(c2108_raw, 12, check_vacuous=False)
        u2108_raw = (
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2108:1 @!@!@\nInvariant InitSafe is violated\n"
        )
        p_u2108_to = evaluate_tlc_timeout_output(u2108_raw, emit_stderr=False)
        p_u2108_ord = parse_tlc_tool_output(u2108_raw, 13, check_vacuous=False)
        u2110_raw = (
            "@!@!@STARTMSG 2185:0 @!@!@\nStarting...\n@!@!@ENDMSG 2185 @!@!@\n"
            "@!@!@STARTMSG 2110:1 @!@!@\nInvariant Safe is violated.\n"
        )
        p_u2110_ord = parse_tlc_tool_output(u2110_raw, 12, check_vacuous=False)
        ok_m2 = (
            p_mix.get("reason") == "TLC_WARNING_REJECTED" and p_mix.get("has_violation_signal") is True
            and p_2108.get("has_violation_signal") is True
            and p_u2108_to.get("has_violation_signal") is True
            and p_u2108_ord.get("reason") == "OUTPUT_TAMPER" and p_u2108_ord.get("has_violation_signal") is True
            and p_u2110_ord.get("reason") == "OUTPUT_TAMPER" and p_u2110_ord.get("has_violation_signal") is True
        )
        record(
            "v12_m2_structured_violation_signal", ok_m2,
            "mix=%s c2108=%s u2108_to=%s u2108_ord=(%s,%s) u2110_ord=(%s,%s)" % (
                p_mix.get("has_violation_signal"), p_2108.get("has_violation_signal"),
                p_u2108_to.get("has_violation_signal"),
                p_u2108_ord.get("reason"), p_u2108_ord.get("has_violation_signal"),
                p_u2110_ord.get("reason"), p_u2110_ord.get("has_violation_signal"),
            ),
        )
    except Exception as exc:
        record("v12_m2_structured_violation_signal", False, str(exc))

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
    selftest_model_results = []
    counts = {"pass_explored": [0, 0], "model_fail_timeout": [0, 0], "parser": [0, 0], "timeout_parser": [0, 0]}
    global EXPLORE_MODE
    saved_explore = EXPLORE_MODE
    _CE_BUDGET_BOX[0] = 131072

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
            selftest_model_results.append(r)
            print("SELFTEST %s kind=model match=%s got=(%s,%s) expected=(%s,%s) | %s" % (
                nm, matched, r["verdict"], r["reason"], spec["verdict"], spec["reason"], format_result_line(r)
            ))

    EXPLORE_MODE = saved_explore
    v11_checks = run_v11_internal_checks()
    v11_passed = sum(1 for _, ok, _ in v11_checks if ok)
    if v11_passed != len(v11_checks):
        all_ok = False
    counts["v11_checks"] = [len(v11_checks), v11_passed]

    v12_checks = run_v12_internal_checks()
    v12_passed = sum(1 for _, ok, _ in v12_checks if ok)
    if v12_passed != len(v12_checks):
        all_ok = False
    selftest_eval_rc = 0 if all_ok else 1

    if JSON_OUT:
        enforce_ce_summary_budget(selftest_model_results)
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
            "v12_checks": [{"name": n, "passed": ok, "detail": d} for n, ok, d in v12_checks],
            "audit_summary": _build_top_audit_summary("selftest", selftest_eval_rc, selftest_model_results),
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
    print("SELFTEST_V12_SUMMARY v12_checks=%d/%d" % (v12_passed, len(v12_checks)))
    print("SELFTEST_SUMMARY total=%d passed=%s" % (len(expected) + len(v11_checks), "YES" if all_ok else "NO"))
    return selftest_eval_rc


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
            err_mode = "explore" if EXPLORE_MODE else "formal"
            err_payload = {
                "tool": "check_tla.sh",
                "status": "error",
                "rc": 2,
                "run_id": RUN_ID,
                "out_dir": RUN_OUT_DIR,
                "error": err_msg,
                "results": [],
                "audit_summary": _build_top_audit_summary(err_mode, 2, []),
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

    _CE_BUDGET_BOX[0] = 131072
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

    if has_fail:
        eval_rc = 1
    elif has_timeout:
        eval_rc = 3
    elif EXPLORE_MODE and all_explored:
        eval_rc = 4
    else:
        eval_rc = 0

    enforce_ce_summary_budget(results)

    mode_str = "explore" if EXPLORE_MODE else "formal"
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
        "audit_summary": _build_top_audit_summary(mode_str, eval_rc, results),
    }
    if not publish_json_outputs(payload, JSON_OUT, json_validated, protected_paths):
        sys.exit(2)

    if EVIDENCE_AUTO:
        print("EVIDENCE_DIR=%s" % RUN_OUT_DIR)

    sys.exit(eval_rc)


if __name__ == "__main__":
    main()
PY
