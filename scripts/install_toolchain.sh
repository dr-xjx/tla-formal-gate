#!/usr/bin/env bash
# User-space (no-root) installer and integrity verifier for TLA+ toolchain:
#   - Eclipse Temurin JRE 21.0.13.1+2 (or --use-system-java with Java >= 17)
#   - tla2tools.jar v1.8.0 (Latest, rev 7c00e6c, build 2026.12.16)
#
# Supported platforms (pinned SHA-256):
#   Linux  x86_64/amd64   | OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz
#   Linux  aarch64/arm64  | OpenJDK21U-jre_aarch64_linux_hotspot_21.0.13.1_2.tar.gz
#   Darwin arm64/aarch64  | OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz
#   Darwin x86_64/amd64   | OpenJDK21U-jre_x64_mac_hotspot_21.0.13.1_2.tar.gz
#
# Optional env vars:
#   TLA_HOME             Install root (default: ~/.local/share/tla)
#   TLA_JAR              Optional path to pre-downloaded tla2tools.jar (still verified against locked SHA-1/SHA-256)
#   TLA_MIRROR_BASE_URL  Optional mirror URL prefix (ignored in --offline mode; falls back to official GitHub releases)
#   UNAME_S / UNAME_M    Override platform detection (primarily for --dry-run / offline archive selection)
#
# Exit codes: 0=ready/verified (or --help/--dry-run succeeded); 2=usage error; 1=missing/tampered/dependency/install error.
set -euo pipefail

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
TLA_HOME_WAS_SET=0
if [ "${TLA_HOME+set}" = "set" ]; then
  TLA_HOME_WAS_SET=1
  if [ -z "$TLA_HOME" ]; then
    echo "ERROR: TLA_HOME is explicitly set but empty" >&2
    exit 2
  fi
else
  TLA_HOME="$HOME/.local/share/tla"
fi
TLA_JAR_WAS_SET=0
if [ "${TLA_JAR+set}" = "set" ]; then
  TLA_JAR_WAS_SET=1
  if [ -z "$TLA_JAR" ]; then
    echo "ERROR: TLA_JAR is explicitly set but empty" >&2
    exit 2
  fi
fi
DIST_DIR_OVERRIDE=""
DIST_DIR_SET=0
USE_SYSTEM_JAVA=0
DRY_RUN=0
OFFLINE_MODE=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install and verify user-space TLA+ toolchain (no root required).

Options:
  --offline           Hard offline mode: never invoke network tools, ignore TLA_MIRROR_BASE_URL,
                      require all needed archives in --dist-dir (or \$TLA_HOME/dist if omitted)
                      or via TLA_JAR; verify all dependencies and staged SHA-256 before writing
  --use-system-java   Reuse system java (>= 17) instead of bundled Temurin JRE 21
  --dist-dir DIR      Offline archive directory containing pre-downloaded jar/jre tarball
  --dry-run           Resolve platform and print planned actions (with --offline: verify local
                      manifest/archives/dependencies and exit non-zero if anything is missing or invalid)
  -h, --help          Show this help message and exit

Environment variables:
  TLA_HOME            Target directory (default: \$HOME/.local/share/tla)
  TLA_JAR             Optional pre-downloaded tla2tools.jar (checksum verified before use)
  TLA_MIRROR_BASE_URL Optional mirror base URL (ignored when --offline is set)
  UNAME_S / UNAME_M   Optional OS/arch overrides (e.g. UNAME_S=Darwin UNAME_M=arm64)

Script directory (realpath): $SCRIPT_DIR
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --offline)
      OFFLINE_MODE=1
      shift
      ;;
    --use-system-java)
      USE_SYSTEM_JAVA=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --dist-dir)
      if [ "$#" -lt 2 ]; then
        echo "ERROR: --dist-dir requires a directory path" >&2
        exit 2
      fi
      if [ "$DIST_DIR_SET" -eq 1 ]; then
        echo "ERROR: duplicate --dist-dir option" >&2
        exit 2
      fi
      if [ -z "$2" ]; then
        echo "ERROR: --dist-dir path must not be empty" >&2
        exit 2
      fi
      case "$2" in
        -*)
          echo "ERROR: --dist-dir value looks like an option: $2" >&2
          exit 2
          ;;
      esac
      DIST_DIR_OVERRIDE="$2"
      DIST_DIR_SET=1
      shift 2
      ;;
    --dist-dir=*)
      val="${1#--dist-dir=}"
      if [ "$DIST_DIR_SET" -eq 1 ]; then
        echo "ERROR: duplicate --dist-dir option" >&2
        exit 2
      fi
      if [ -z "$val" ]; then
        echo "ERROR: --dist-dir path must not be empty" >&2
        exit 2
      fi
      DIST_DIR_OVERRIDE="$val"
      DIST_DIR_SET=1
      shift
      ;;
    *)
      echo "ERROR: unknown option: $1 (try --help)" >&2
      exit 2
      ;;
  esac
done

if [ -z "$TLA_HOME" ]; then
  echo "ERROR: TLA_HOME must not be empty" >&2
  exit 2
fi

if [ "$DIST_DIR_SET" -eq 1 ]; then
  if [ -e "$DIST_DIR_OVERRIDE" ] && [ ! -d "$DIST_DIR_OVERRIDE" ]; then
    echo "ERROR: --dist-dir is not a directory: $DIST_DIR_OVERRIDE" >&2
    exit 2
  fi
fi

DIST_DIR="${DIST_DIR_OVERRIDE:-$TLA_HOME/dist}"
JRE_DIR="$TLA_HOME/jre"
JAR_DEST="$TLA_HOME/tla2tools.jar"
VERSIONS_FILE="$TLA_HOME/VERSIONS.txt"
if [ "$OFFLINE_MODE" -eq 1 ]; then
  MIRROR_BASE=""
else
  MIRROR_BASE="${TLA_MIRROR_BASE_URL:-}"
fi

JRE_RELEASE="jdk-21.0.13.1+2"
TLA_JAR_NAME="tla2tools.jar"
TLA_JAR_TAG="v1.8.0 (Latest, rev 7c00e6c, build 2026.12.16)"
TLA_JAR_URL="https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar"
# Official v1.8.0 Release checksums (SHA-1) and pinned SHA-256
TLA_JAR_SHA1="1c51072ec63f25eeb1fc23c2b069f960c8f5b225"
TLA_JAR_SHA256="b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7"

OS_RAW="${UNAME_S:-$(uname -s)}"
ARCH_RAW="${UNAME_M:-$(uname -m)}"

PLATFORM_KEY=""
JRE_TAR_NAME=""
JRE_URL=""
JRE_TAR_SHA256=""

case "${OS_RAW}/${ARCH_RAW}" in
  Linux/x86_64|Linux/amd64)
    PLATFORM_KEY="linux/x64"
    JRE_TAR_NAME="OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz"
    JRE_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz"
    JRE_TAR_SHA256="18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0"
    ;;
  Linux/aarch64|Linux/arm64)
    PLATFORM_KEY="linux/aarch64"
    JRE_TAR_NAME="OpenJDK21U-jre_aarch64_linux_hotspot_21.0.13.1_2.tar.gz"
    JRE_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_aarch64_linux_hotspot_21.0.13.1_2.tar.gz"
    JRE_TAR_SHA256="52bc58323d9266538a6361a3cf8365fc1186dd9510d7f33f623681c4aabb7e72"
    ;;
  Darwin/arm64|Darwin/aarch64)
    PLATFORM_KEY="mac/aarch64"
    JRE_TAR_NAME="OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz"
    JRE_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz"
    JRE_TAR_SHA256="848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260"
    ;;
  Darwin/x86_64|Darwin/amd64)
    PLATFORM_KEY="mac/x64"
    JRE_TAR_NAME="OpenJDK21U-jre_x64_mac_hotspot_21.0.13.1_2.tar.gz"
    JRE_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_x64_mac_hotspot_21.0.13.1_2.tar.gz"
    JRE_TAR_SHA256="10cee6ba4cd83fd4613a3f0bb3ef9dddd68c68d5f3ccfcc7e456707c9e1eafe0"
    ;;
  *)
    if [ "$USE_SYSTEM_JAVA" -eq 1 ]; then
      PLATFORM_KEY="${OS_RAW}/${ARCH_RAW} (system-java)"
    else
      echo "ERROR: unsupported platform ${OS_RAW}/${ARCH_RAW}; retry with --use-system-java (requires Java >= 17)" >&2
      exit 1
    fi
    ;;
esac

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "ERROR: neither sha256sum nor shasum is available" >&2
    return 1
  fi
}

sha1_of() {
  if command -v sha1sum >/dev/null 2>&1; then
    sha1sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 1 "$1" | awk '{print $1}'
  else
    echo "ERROR: neither sha1sum nor shasum is available" >&2
    return 1
  fi
}

check_dependencies() {
  local missing=()
  local cmd

  if [ -z "${BASH_VERSINFO[0]:-}" ]; then
    missing+=("bash")
  fi

  for cmd in python3 awk mktemp tar gzip find cp mv rm mkdir chmod head dirname basename cat env; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done

  if command -v timeout >/dev/null 2>&1; then
    if ! timeout --kill-after=1 5 sh -c ':' >/dev/null 2>&1; then
      missing+=("timeout(--kill-after)")
    fi
  elif command -v gtimeout >/dev/null 2>&1; then
    if ! gtimeout --kill-after=1 5 sh -c ':' >/dev/null 2>&1; then
      missing+=("gtimeout(--kill-after)")
    fi
  else
    missing+=("timeout|gtimeout(--kill-after)")
  fi

  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    missing+=("sha256sum|shasum")
  fi

  if ! command -v sha1sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    missing+=("sha1sum|shasum")
  fi

  if [ "${#missing[@]}" -gt 0 ]; then
    echo "ERROR: missing required dependencies: ${missing[*]}" >&2
    return 1
  fi
  return 0
}

find_jre_files() {
  local root="$1"
  FOUND_JAVA=""
  FOUND_LIBJVM=""
  local cand_java cand_lib
  for cand_java in "$root/bin/java" "$root/Contents/Home/bin/java"; do
    if [ -x "$cand_java" ] && [ -f "$cand_java" ] && [ ! -L "$cand_java" ]; then
      FOUND_JAVA="$cand_java"
      break
    fi
  done
  for cand_lib in \
    "$root/lib/server/libjvm.so" \
    "$root/lib/server/libjvm.dylib" \
    "$root/Contents/Home/lib/server/libjvm.dylib" \
    "$root/Contents/Home/lib/server/libjvm.so"; do
    if [ -f "$cand_lib" ] && [ ! -L "$cand_lib" ]; then
      FOUND_LIBJVM="$cand_lib"
      break
    fi
  done
}

find_system_java() {
  local cand=""
  if [ -n "${JAVA_HOME:-}" ] && [ -x "${JAVA_HOME}/bin/java" ]; then
    cand="${JAVA_HOME}/bin/java"
  elif command -v java >/dev/null 2>&1; then
    cand="$(command -v java)"
  fi
  if [ -z "$cand" ]; then
    echo "ERROR: --use-system-java requested, but no java found in JAVA_HOME or PATH" >&2
    return 1
  fi
  local real_java
  if command -v python3 >/dev/null 2>&1; then
    real_java="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$cand")"
  else
    real_java="$cand"
  fi
  local ver_txt major
  ver_txt="$(env -i PATH=/usr/bin:/bin "$real_java" -version 2>&1 || true)"
  major="$(printf '%s\n' "$ver_txt" | awk -F'"' '/version/ { split($2, a, "."); if (a[1] == "1") print a[2]; else print a[1]; exit }')"
  case "$major" in
    ''|*[!0-9]*) major=0 ;;
  esac
  if [ "$major" -lt 17 ]; then
    echo "ERROR: system java ($real_java) version must be >= 17 (detected major=$major)" >&2
    return 1
  fi
  SYS_JAVA_BIN="$real_java"
  SYS_JAVA_VER_LINE="$(printf '%s\n' "$ver_txt" | awk 'NR==1 {print; exit}')"
  SYS_JAVA_HOME="$(cd "$(dirname "$real_java")/.." && pwd)"
  SYS_LIBJVM=""
  local cand_lib
  for cand_lib in \
    "$SYS_JAVA_HOME/lib/server/libjvm.so" \
    "$SYS_JAVA_HOME/lib/server/libjvm.dylib" \
    "$SYS_JAVA_HOME/jre/lib/amd64/server/libjvm.so" \
    "$SYS_JAVA_HOME/jre/lib/aarch64/server/libjvm.so"; do
    if [ -f "$cand_lib" ] && [ ! -L "$cand_lib" ]; then
      SYS_LIBJVM="$cand_lib"
      break
    fi
  done
  if [ -z "$SYS_LIBJVM" ] || [ ! -r "$SYS_LIBJVM" ]; then
    echo "ERROR: system java ($real_java) missing readable non-symlink libjvm.{so,dylib} under $SYS_JAVA_HOME" >&2
    return 1
  fi
}

check_offline_source_file() {
  local label="$1"
  local path="$2"
  local filename="$3"
  local exp_sha256="$4"
  local exp_sha1="${5:-}"

  if [ ! -e "$path" ]; then
    OFFLINE_ERRORS+=("MISSING $label: file=$filename path=$path platform=$PLATFORM_KEY expected_sha256=$exp_sha256")
    return 1
  fi
  if [ -L "$path" ]; then
    OFFLINE_ERRORS+=("SYMLINK $label: file=$filename path=$path (symlinks forbidden)")
    return 1
  fi
  if [ ! -f "$path" ]; then
    OFFLINE_ERRORS+=("NOT_REGULAR $label: file=$filename path=$path")
    return 1
  fi
  if [ ! -r "$path" ]; then
    OFFLINE_ERRORS+=("UNREADABLE $label: file=$filename path=$path")
    return 1
  fi
  local act_sha256 act_sha1
  act_sha256="$(sha256_of "$path")" || {
    OFFLINE_ERRORS+=("HASH_ERR $label: failed to compute sha256 for $path")
    return 1
  }
  if [ "$act_sha256" != "$exp_sha256" ]; then
    OFFLINE_ERRORS+=("SHA256_MISMATCH $label: file=$filename path=$path platform=$PLATFORM_KEY expected=$exp_sha256 got=$act_sha256")
    return 1
  fi
  if [ -n "$exp_sha1" ]; then
    act_sha1="$(sha1_of "$path")" || {
      OFFLINE_ERRORS+=("HASH_ERR $label: failed to compute sha1 for $path")
      return 1
    }
    if [ "$act_sha1" != "$exp_sha1" ]; then
      OFFLINE_ERRORS+=("SHA1_MISMATCH $label: file=$filename path=$path expected=$exp_sha1 got=$act_sha1")
      return 1
    fi
  fi
  return 0
}

check_cross_mode_conflict() {
  local rec_mode=""
  if [ -f "$VERSIONS_FILE" ]; then
    rec_mode="$(awk -F= '$1 == "JAVA_MODE" { sub(/^[^=]*=/, ""); print; exit }' "$VERSIONS_FILE")"
  fi
  if [ "$USE_SYSTEM_JAVA" -eq 1 ]; then
    if [ -e "$JRE_DIR" ]; then
      echo "ERROR: existing bundled JRE detected at $JRE_DIR; refusing to mix system-java into this TLA_HOME (use a separate TLA_HOME)" >&2
      return 1
    fi
    if [ -f "$VERSIONS_FILE" ] && [ "$rec_mode" != "system" ]; then
      echo "ERROR: existing bundled installation detected at $TLA_HOME; refusing to mix system-java into this TLA_HOME (use a separate TLA_HOME)" >&2
      return 1
    fi
  else
    if [ -f "$VERSIONS_FILE" ] && [ "$rec_mode" = "system" ]; then
      echo "ERROR: existing system-java installation detected at $TLA_HOME; refusing to mix bundled JRE into this TLA_HOME (use a separate TLA_HOME)" >&2
      return 1
    fi
  fi
  return 0
}

# Offline validation helper: collects ALL missing/invalid items before returning.
validate_offline_inputs() {
  OFFLINE_ERRORS=()
  OFFLINE_JAR_SRC=""
  OFFLINE_JRE_SRC=""

  if [ "$DIST_DIR_SET" -eq 1 ] && [ ! -d "$DIST_DIR" ]; then
    OFFLINE_ERRORS+=("MISSING dist_dir: path=$DIST_DIR platform=$PLATFORM_KEY")
  fi

  if [ "$TLA_JAR_WAS_SET" -eq 1 ]; then
    OFFLINE_JAR_SRC="$TLA_JAR"
  else
    OFFLINE_JAR_SRC="$DIST_DIR/$TLA_JAR_NAME"
  fi
  check_offline_source_file "jar" "$OFFLINE_JAR_SRC" "$TLA_JAR_NAME" "$TLA_JAR_SHA256" "$TLA_JAR_SHA1" || true

  if [ "$USE_SYSTEM_JAVA" -eq 1 ]; then
    if ! SYS_JAVA_BIN="" SYS_JAVA_VER_LINE="" SYS_JAVA_HOME="" SYS_LIBJVM="" find_system_java >/dev/null 2>&1; then
      OFFLINE_ERRORS+=("MISSING_OR_OLD system_java: java >= 17 required for --use-system-java")
    fi
  else
    OFFLINE_JRE_SRC="$DIST_DIR/$JRE_TAR_NAME"
    check_offline_source_file "jre" "$OFFLINE_JRE_SRC" "$JRE_TAR_NAME" "$JRE_TAR_SHA256" "" || true
  fi

  if [ "${#OFFLINE_ERRORS[@]}" -gt 0 ]; then
    echo "ERROR: offline preflight failed for platform=$PLATFORM_KEY (network disabled):" >&2
    local e
    for e in "${OFFLINE_ERRORS[@]}"; do
      echo "  - $e" >&2
    done
    return 1
  fi
  return 0
}

if [ "$DRY_RUN" -eq 1 ]; then
  echo "DRY_RUN platform=$PLATFORM_KEY os=$OS_RAW arch=$ARCH_RAW"
  echo "DRY_RUN offline=$([ "$OFFLINE_MODE" -eq 1 ] && echo yes || echo no)"
  echo "DRY_RUN tla_home=$TLA_HOME"
  echo "DRY_RUN dist_dir=$DIST_DIR"
  echo "DRY_RUN jar_name=$TLA_JAR_NAME"
  echo "DRY_RUN jar_url=$TLA_JAR_URL"
  echo "DRY_RUN jar_sha1=$TLA_JAR_SHA1"
  echo "DRY_RUN jar_sha256=$TLA_JAR_SHA256"
  if [ -n "${TLA_JAR:-}" ]; then
    echo "DRY_RUN jar_source=env:TLA_JAR ($TLA_JAR)"
    if [ -f "$TLA_JAR" ] && [ ! -L "$TLA_JAR" ]; then
      echo "DRY_RUN dist_jar_present=yes"
    else
      echo "DRY_RUN dist_jar_present=no"
    fi
  elif [ -f "$DIST_DIR/$TLA_JAR_NAME" ] && [ ! -L "$DIST_DIR/$TLA_JAR_NAME" ]; then
    echo "DRY_RUN dist_jar_present=yes"
  else
    echo "DRY_RUN dist_jar_present=no"
  fi
  if [ "$USE_SYSTEM_JAVA" -eq 1 ]; then
    echo "DRY_RUN java_mode=system"
    if SYS_JAVA_BIN="" SYS_JAVA_VER_LINE="" SYS_JAVA_HOME="" SYS_LIBJVM="" find_system_java; then
      echo "DRY_RUN system_java_check=ok"
    else
      echo "DRY_RUN system_java_check=missing_or_too_old"
    fi
  else
    echo "DRY_RUN java_mode=bundled_temurin"
    echo "DRY_RUN jre_release=$JRE_RELEASE"
    echo "DRY_RUN jre_archive=$JRE_TAR_NAME"
    echo "DRY_RUN jre_url=$JRE_URL"
    echo "DRY_RUN jre_sha256=$JRE_TAR_SHA256"
    if [ -f "$DIST_DIR/$JRE_TAR_NAME" ] && [ ! -L "$DIST_DIR/$JRE_TAR_NAME" ]; then
      echo "DRY_RUN dist_jre_present=yes"
    else
      echo "DRY_RUN dist_jre_present=no"
    fi
  fi
  if [ "$OFFLINE_MODE" -eq 1 ]; then
    dry_ok=0
    check_dependencies || dry_ok=1
    check_cross_mode_conflict || dry_ok=1
    validate_offline_inputs || dry_ok=1
    if [ "$dry_ok" -ne 0 ]; then
      echo "DRY_RUN offline_check=FAIL"
      exit 1
    fi
    echo "DRY_RUN offline_check=OK"
  fi
  exit 0
fi

# Run dependency preflight and cross-mode conflict check before creating directories or touching cache.
check_dependencies || exit 1
check_cross_mode_conflict || exit 1

if [ "$OFFLINE_MODE" -eq 1 ]; then
  validate_offline_inputs || exit 1
fi

TMP_WORK=""
REPLACE_IN_PROGRESS=0
REPLACE_COMMITTED=0
JRE_BACKUP=""
JAR_BACKUP=""
VERSIONS_BACKUP=""
HAD_JRE=0
HAD_JAR=0
HAD_VERSIONS=0
JRE_OLD_MOVED=0
NEW_JRE_PLACED=0
NEW_JAR_PLACED=0
NEW_VERSIONS_PLACED=0
KEEP_TMP_ON_ERR=0

cleanup() {
  local rc=$?
  if [ "$REPLACE_IN_PROGRESS" -eq 1 ] && [ "$REPLACE_COMMITTED" -eq 0 ]; then
    if [ "$NEW_VERSIONS_PLACED" -eq 1 ]; then
      if [ "$HAD_VERSIONS" -eq 1 ] && [ -n "$VERSIONS_BACKUP" ] && [ -f "$VERSIONS_BACKUP" ]; then
        if ! mv -f "$VERSIONS_BACKUP" "$VERSIONS_FILE"; then
          echo "ERROR: failed to restore VERSIONS.txt backup from $VERSIONS_BACKUP" >&2
          KEEP_TMP_ON_ERR=1
        fi
      elif [ "$HAD_VERSIONS" -eq 0 ]; then
        rm -f "$VERSIONS_FILE" 2>/dev/null || true
      fi
    fi
    if [ "$NEW_JAR_PLACED" -eq 1 ]; then
      if [ "$HAD_JAR" -eq 1 ] && [ -n "$JAR_BACKUP" ] && [ -f "$JAR_BACKUP" ]; then
        if ! mv -f "$JAR_BACKUP" "$JAR_DEST"; then
          echo "ERROR: failed to restore tla2tools.jar backup from $JAR_BACKUP" >&2
          KEEP_TMP_ON_ERR=1
        fi
      elif [ "$HAD_JAR" -eq 0 ]; then
        rm -f "$JAR_DEST" 2>/dev/null || true
      fi
    fi
    if [ "$JRE_OLD_MOVED" -eq 1 ] || [ "$NEW_JRE_PLACED" -eq 1 ]; then
      if [ "$HAD_JRE" -eq 1 ] && [ "$JRE_OLD_MOVED" -eq 1 ] && [ -n "$JRE_BACKUP" ] && [ -d "$JRE_BACKUP" ]; then
        rm -rf "$JRE_DIR" 2>/dev/null || true
        if ! mv "$JRE_BACKUP" "$JRE_DIR"; then
          echo "ERROR: failed to restore JRE backup from $JRE_BACKUP" >&2
          KEEP_TMP_ON_ERR=1
        fi
      elif [ "$HAD_JRE" -eq 0 ] && [ "$NEW_JRE_PLACED" -eq 1 ]; then
        rm -rf "$JRE_DIR" 2>/dev/null || true
      fi
    fi
  fi
  if [ "$KEEP_TMP_ON_ERR" -eq 1 ]; then
    echo "ERROR: preserving staging/backup directory for manual recovery: $TMP_WORK" >&2
  elif [ -n "$TMP_WORK" ] && [ -d "$TMP_WORK" ]; then
    rm -rf "$TMP_WORK"
  fi
  exit "$rc"
}
trap cleanup EXIT

download_raw() {
  if [ "$OFFLINE_MODE" -eq 1 ]; then
    echo "ERROR: network access forbidden in --offline mode (attempted URL: $1)" >&2
    return 1
  fi
  local url="$1"
  local dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$dest" "$url"
  else
    echo "ERROR: neither curl nor wget is available" >&2
    return 1
  fi
}

download_with_mirror() {
  if [ "$OFFLINE_MODE" -eq 1 ]; then
    echo "ERROR: network access forbidden in --offline mode (refusing to fetch $1)" >&2
    return 1
  fi
  local filename="$1"
  local fallback_url="$2"
  local dest="$3"
  if [ -n "$MIRROR_BASE" ]; then
    local mirror_url="${MIRROR_BASE%/}/$filename"
    if download_raw "$mirror_url" "$dest" 2>/dev/null; then
      return 0
    fi
    echo "WARN: mirror download failed ($mirror_url), falling back to $fallback_url" >&2
  fi
  download_raw "$fallback_url" "$dest"
}

read_versions_field() {
  local key="$1"
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$VERSIONS_FILE"
}

mkdir -p "$TLA_HOME"
STORE_DIST_DIR="$TLA_HOME/dist"
TMP_WORK="$(mktemp -d "$TLA_HOME/.install_stage.XXXXXX")"

LOCAL_JAR="${TLA_JAR:-$DIST_DIR/$TLA_JAR_NAME}"
DIST_JAR="$STORE_DIST_DIR/$TLA_JAR_NAME"
STAGED_JAR="$TMP_WORK/$TLA_JAR_NAME.staged"
STAGED_JRE="$TMP_WORK/$JRE_TAR_NAME.staged"

# 1. Stage and verify tla2tools.jar (never write cache before JRE is also verified)
if [ "$OFFLINE_MODE" -eq 1 ]; then
  cp "$OFFLINE_JAR_SRC" "$STAGED_JAR"
  actual_jar_sha1="$(sha1_of "$STAGED_JAR")"
  actual_jar_sha256="$(sha256_of "$STAGED_JAR")"
  if [ "$actual_jar_sha1" != "$TLA_JAR_SHA1" ] || [ "$actual_jar_sha256" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: staged offline jar checksum mismatch: $OFFLINE_JAR_SRC" >&2
    echo "  expected sha256=$TLA_JAR_SHA256, got=$actual_jar_sha256" >&2
    exit 1
  fi
elif [ -n "${TLA_JAR:-}" ]; then
  if [ -L "$LOCAL_JAR" ] || [ ! -f "$LOCAL_JAR" ] || [ ! -r "$LOCAL_JAR" ]; then
    echo "ERROR: TLA_JAR missing, unreadable, or not a regular file: $LOCAL_JAR" >&2
    exit 1
  fi
  cp "$LOCAL_JAR" "$STAGED_JAR"
  actual_jar_sha1="$(sha1_of "$STAGED_JAR")"
  actual_jar_sha256="$(sha256_of "$STAGED_JAR")"
  if [ "$actual_jar_sha1" != "$TLA_JAR_SHA1" ] || [ "$actual_jar_sha256" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: TLA_JAR checksum mismatch (tampered?): $LOCAL_JAR" >&2
    echo "  expected sha256=$TLA_JAR_SHA256, got=$actual_jar_sha256" >&2
    exit 1
  fi
elif [ -e "$LOCAL_JAR" ]; then
  if [ -L "$LOCAL_JAR" ] || [ ! -f "$LOCAL_JAR" ] || [ ! -r "$LOCAL_JAR" ]; then
    echo "ERROR: invalid dist jar file type or unreadable: $LOCAL_JAR" >&2
    exit 1
  fi
  cp "$LOCAL_JAR" "$STAGED_JAR"
  actual_jar_sha1="$(sha1_of "$STAGED_JAR")"
  actual_jar_sha256="$(sha256_of "$STAGED_JAR")"
  if [ "$actual_jar_sha1" != "$TLA_JAR_SHA1" ] || [ "$actual_jar_sha256" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: dist jar checksum mismatch (tampered?): $LOCAL_JAR" >&2
    echo "  expected sha256=$TLA_JAR_SHA256, got=$actual_jar_sha256" >&2
    exit 1
  fi
elif [ "$DIST_DIR_SET" -eq 0 ] && [ -e "$DIST_JAR" ]; then
  if [ -L "$DIST_JAR" ] || [ ! -f "$DIST_JAR" ] || [ ! -r "$DIST_JAR" ]; then
    echo "ERROR: invalid dist jar file type or unreadable: $DIST_JAR" >&2
    exit 1
  fi
  cp "$DIST_JAR" "$STAGED_JAR"
  actual_jar_sha1="$(sha1_of "$STAGED_JAR")"
  actual_jar_sha256="$(sha256_of "$STAGED_JAR")"
  if [ "$actual_jar_sha1" != "$TLA_JAR_SHA1" ] || [ "$actual_jar_sha256" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: dist jar checksum mismatch (tampered?): $DIST_JAR" >&2
    echo "  expected sha256=$TLA_JAR_SHA256, got=$actual_jar_sha256" >&2
    exit 1
  fi
elif [ -e "$DIST_JAR" ]; then
  # Explicit --dist-dir omitted jar in online mode: fall back to cache check for online mode compatibility
  if [ -L "$DIST_JAR" ] || [ ! -f "$DIST_JAR" ] || [ ! -r "$DIST_JAR" ]; then
    echo "ERROR: invalid dist jar file type or unreadable: $DIST_JAR" >&2
    exit 1
  fi
  cp "$DIST_JAR" "$STAGED_JAR"
  actual_jar_sha1="$(sha1_of "$STAGED_JAR")"
  actual_jar_sha256="$(sha256_of "$STAGED_JAR")"
  if [ "$actual_jar_sha1" != "$TLA_JAR_SHA1" ] || [ "$actual_jar_sha256" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: dist jar checksum mismatch (tampered?): $DIST_JAR" >&2
    echo "  expected sha256=$TLA_JAR_SHA256, got=$actual_jar_sha256" >&2
    exit 1
  fi
else
  echo "Downloading $TLA_JAR_NAME ..."
  download_with_mirror "$TLA_JAR_NAME" "$TLA_JAR_URL" "$STAGED_JAR"
  actual_jar_sha1="$(sha1_of "$STAGED_JAR")"
  actual_jar_sha256="$(sha256_of "$STAGED_JAR")"
  if [ "$actual_jar_sha1" != "$TLA_JAR_SHA1" ] || [ "$actual_jar_sha256" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: downloaded tla2tools.jar checksum mismatch" >&2
    exit 1
  fi
fi

# 2. System Java mode (--use-system-java)
if [ "$USE_SYSTEM_JAVA" -eq 1 ]; then
  SYS_JAVA_BIN=""
  SYS_JAVA_VER_LINE=""
  SYS_JAVA_HOME=""
  SYS_LIBJVM=""
  find_system_java

  if [ -f "$VERSIONS_FILE" ] && [ -f "$JAR_DEST" ] && [ ! -L "$JAR_DEST" ]; then
    rec_mode="$(read_versions_field "JAVA_MODE")"
    rec_jar_sha256="$(read_versions_field "TLA_JAR_SHA256")"
    rec_sys_java="$(read_versions_field "SYSTEM_JAVA_BIN")"
    rec_java_sha256="$(read_versions_field "JAVA_BIN_SHA256")"
    rec_libjvm_sha256="$(read_versions_field "LIBJVM_SHA256")"
    cur_jar_sha256="$(sha256_of "$JAR_DEST")"
    cur_java_sha256="$(sha256_of "$SYS_JAVA_BIN")"
    cur_libjvm_sha256="$(sha256_of "$SYS_LIBJVM")"
    if [ "$rec_mode" = "system" ] && [ "$cur_jar_sha256" = "$TLA_JAR_SHA256" ] && [ "$rec_jar_sha256" = "$TLA_JAR_SHA256" ] && [ "$rec_sys_java" = "$SYS_JAVA_BIN" ] && [ -n "$rec_java_sha256" ] && [ "$rec_java_sha256" = "$cur_java_sha256" ] && [ -n "$rec_libjvm_sha256" ] && [ "$rec_libjvm_sha256" = "$cur_libjvm_sha256" ]; then
      mkdir -p "$STORE_DIST_DIR"
      if [ ! -e "$DIST_JAR" ] || [ "$(sha256_of "$DIST_JAR")" != "$TLA_JAR_SHA256" ]; then
        cp "$STAGED_JAR" "$TMP_WORK/$TLA_JAR_NAME.cache"
        mv -f "$TMP_WORK/$TLA_JAR_NAME.cache" "$DIST_JAR"
      fi
      echo "TLA+ toolchain already installed and verified at $TLA_HOME (system java)"
      exit 0
    fi
  fi

  chmod 0644 "$STAGED_JAR"
  if [ "$(sha256_of "$STAGED_JAR")" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: staged tla2tools.jar checksum mismatch" >&2
    exit 1
  fi

  tlc_out="$(env -i PATH=/usr/bin:/bin "$SYS_JAVA_BIN" -cp "$STAGED_JAR" tlc2.TLC 2>&1 || true)"
  tlc_ver_line="$(printf '%s\n' "$tlc_out" | awk '/^TLC2 Version/ {print; exit}')"
  if [ -z "$SYS_JAVA_VER_LINE" ] || [ -z "$tlc_ver_line" ]; then
    echo "ERROR: staged toolchain failed smoke execution with system java ($SYS_JAVA_BIN)" >&2
    exit 1
  fi

  sys_java_sha256="$(sha256_of "$SYS_JAVA_BIN")"
  if [ -z "$SYS_LIBJVM" ] || [ ! -f "$SYS_LIBJVM" ] || [ -L "$SYS_LIBJVM" ] || [ ! -r "$SYS_LIBJVM" ]; then
    echo "ERROR: system java libjvm missing, symlinked, or unreadable ($SYS_LIBJVM)" >&2
    exit 1
  fi
  sys_libjvm_sha256="$(sha256_of "$SYS_LIBJVM")"
  if [ -z "$sys_java_sha256" ] || [ -z "$sys_libjvm_sha256" ]; then
    echo "ERROR: failed to compute valid SHA-256 for system java or libjvm" >&2
    exit 1
  fi

  cat > "$TMP_WORK/VERSIONS.txt.new" <<EOF
JAVA_MODE=system
SYSTEM_JAVA_BIN=$SYS_JAVA_BIN
JRE_VERSION=$SYS_JAVA_VER_LINE
JAVA_BIN_SHA256=$sys_java_sha256
LIBJVM_SHA256=$sys_libjvm_sha256
TLA_JAR_RELEASE=$TLA_JAR_TAG
TLA_JAR_URL=$TLA_JAR_URL
TLA2TOOLS_VERSION=$tlc_ver_line
DIST_JAR_SHA1=$TLA_JAR_SHA1
DIST_JAR_SHA256=$TLA_JAR_SHA256
TLA_JAR_SHA256=$TLA_JAR_SHA256
EOF

  mkdir -p "$STORE_DIST_DIR"
  cp "$STAGED_JAR" "$TMP_WORK/$TLA_JAR_NAME.cache"
  mv -f "$TMP_WORK/$TLA_JAR_NAME.cache" "$DIST_JAR"
  mv -f "$STAGED_JAR" "$JAR_DEST"
  mv -f "$TMP_WORK/VERSIONS.txt.new" "$VERSIONS_FILE"
  echo "Installed TLA+ toolchain at $TLA_HOME (system java: $SYS_JAVA_BIN)"
  cat "$VERSIONS_FILE"
  exit 0
fi

# 3. Bundled Temurin JRE mode (default) — stage and verify BEFORE touching cache or existing install
LOCAL_JRE="$DIST_DIR/$JRE_TAR_NAME"
DIST_JRE="$STORE_DIST_DIR/$JRE_TAR_NAME"

if [ "$OFFLINE_MODE" -eq 1 ]; then
  cp "$OFFLINE_JRE_SRC" "$STAGED_JRE"
  actual_jre_tar_sha256="$(sha256_of "$STAGED_JRE")"
  if [ "$actual_jre_tar_sha256" != "$JRE_TAR_SHA256" ]; then
    echo "ERROR: staged offline JRE archive checksum mismatch: $OFFLINE_JRE_SRC" >&2
    echo "  expected sha256=$JRE_TAR_SHA256, got=$actual_jre_tar_sha256" >&2
    exit 1
  fi
elif [ -e "$LOCAL_JRE" ]; then
  if [ -L "$LOCAL_JRE" ] || [ ! -f "$LOCAL_JRE" ] || [ ! -r "$LOCAL_JRE" ]; then
    echo "ERROR: invalid dist jre archive type or unreadable: $LOCAL_JRE" >&2
    exit 1
  fi
  cp "$LOCAL_JRE" "$STAGED_JRE"
  actual_jre_tar_sha256="$(sha256_of "$STAGED_JRE")"
  if [ "$actual_jre_tar_sha256" != "$JRE_TAR_SHA256" ]; then
    echo "ERROR: dist JRE archive checksum mismatch (tampered?): $LOCAL_JRE" >&2
    echo "  expected sha256=$JRE_TAR_SHA256, got=$actual_jre_tar_sha256" >&2
    exit 1
  fi
elif [ -e "$DIST_JRE" ]; then
  if [ -L "$DIST_JRE" ] || [ ! -f "$DIST_JRE" ] || [ ! -r "$DIST_JRE" ]; then
    echo "ERROR: invalid dist jre archive type or unreadable: $DIST_JRE" >&2
    exit 1
  fi
  cp "$DIST_JRE" "$STAGED_JRE"
  actual_jre_tar_sha256="$(sha256_of "$STAGED_JRE")"
  if [ "$actual_jre_tar_sha256" != "$JRE_TAR_SHA256" ]; then
    echo "ERROR: dist JRE archive checksum mismatch (tampered?): $DIST_JRE" >&2
    echo "  expected sha256=$JRE_TAR_SHA256, got=$actual_jre_tar_sha256" >&2
    exit 1
  fi
else
  echo "Downloading $JRE_TAR_NAME ($PLATFORM_KEY) ..."
  download_with_mirror "$JRE_TAR_NAME" "$JRE_URL" "$STAGED_JRE"
  actual_jre_tar_sha256="$(sha256_of "$STAGED_JRE")"
  if [ "$actual_jre_tar_sha256" != "$JRE_TAR_SHA256" ]; then
    echo "ERROR: downloaded JRE archive checksum mismatch" >&2
    exit 1
  fi
fi

# 4. Idempotent verification of already installed toolchain
if [ -f "$VERSIONS_FILE" ] && [ -f "$JAR_DEST" ] && [ ! -L "$JAR_DEST" ] && [ -d "$JRE_DIR" ]; then
  find_jre_files "$JRE_DIR"
  if [ -n "$FOUND_JAVA" ] && [ -n "$FOUND_LIBJVM" ]; then
    rec_jar_sha256="$(read_versions_field "TLA_JAR_SHA256")"
    rec_java_sha256="$(read_versions_field "JAVA_BIN_SHA256")"
    rec_libjvm_sha256="$(read_versions_field "LIBJVM_SHA256")"
    rec_dist_jre_sha256="$(read_versions_field "DIST_JRE_SHA256")"
    rec_dist_jar_sha256="$(read_versions_field "DIST_JAR_SHA256")"
    cur_jar_sha256="$(sha256_of "$JAR_DEST")"
    cur_java_sha256="$(sha256_of "$FOUND_JAVA")"
    cur_libjvm_sha256="$(sha256_of "$FOUND_LIBJVM")"
    if [ "$cur_jar_sha256" != "$TLA_JAR_SHA256" ] || [ "$cur_jar_sha256" != "$rec_jar_sha256" ]; then
      echo "ERROR: installed tla2tools.jar checksum mismatch (tampered?): $JAR_DEST" >&2
      exit 1
    fi
    if [ -z "$rec_java_sha256" ] || [ "$cur_java_sha256" != "$rec_java_sha256" ]; then
      echo "ERROR: installed java binary checksum mismatch (tampered?): $FOUND_JAVA" >&2
      exit 1
    fi
    if [ -n "$rec_libjvm_sha256" ]; then
      if [ "$cur_libjvm_sha256" != "$rec_libjvm_sha256" ]; then
        echo "ERROR: installed libjvm checksum mismatch (tampered?): $FOUND_LIBJVM" >&2
        exit 1
      fi
      if [ "$rec_dist_jre_sha256" = "$JRE_TAR_SHA256" ] && [ "$rec_dist_jar_sha256" = "$TLA_JAR_SHA256" ]; then
        mkdir -p "$STORE_DIST_DIR"
        if [ ! -e "$DIST_JAR" ] || [ "$(sha256_of "$DIST_JAR")" != "$TLA_JAR_SHA256" ]; then
          cp "$STAGED_JAR" "$TMP_WORK/$TLA_JAR_NAME.cache"
          mv -f "$TMP_WORK/$TLA_JAR_NAME.cache" "$DIST_JAR"
        fi
        if [ ! -e "$DIST_JRE" ] || [ "$(sha256_of "$DIST_JRE")" != "$JRE_TAR_SHA256" ]; then
          cp "$STAGED_JRE" "$TMP_WORK/$JRE_TAR_NAME.cache"
          mv -f "$TMP_WORK/$JRE_TAR_NAME.cache" "$DIST_JRE"
        fi
        echo "TLA+ toolchain already installed and verified at $TLA_HOME"
        exit 0
      fi
    fi
  fi
elif [ -e "$JAR_DEST" ]; then
  if [ ! -f "$JAR_DEST" ] || [ -L "$JAR_DEST" ] || [ "$(sha256_of "$JAR_DEST")" != "$TLA_JAR_SHA256" ]; then
    echo "ERROR: existing $JAR_DEST fails integrity check" >&2
    exit 1
  fi
fi

# 5. Extract and verify from staged copies, then atomically replace install + cache
mkdir -p "$TMP_WORK/extract"
tar -xzf "$STAGED_JRE" -C "$TMP_WORK/extract"
extracted_root="$(find "$TMP_WORK/extract" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [ -z "$extracted_root" ]; then
  echo "ERROR: extracted JRE archive produced no top-level directory" >&2
  exit 1
fi
find_jre_files "$extracted_root"
if [ -z "$FOUND_JAVA" ] || [ -z "$FOUND_LIBJVM" ]; then
  echo "ERROR: extracted JRE missing bin/java or libjvm.{so,dylib}" >&2
  exit 1
fi

chmod 0644 "$STAGED_JAR"
if [ "$(sha256_of "$STAGED_JAR")" != "$TLA_JAR_SHA256" ]; then
  echo "ERROR: staged tla2tools.jar checksum mismatch" >&2
  exit 1
fi

jre_out="$(env -i PATH=/usr/bin:/bin "$FOUND_JAVA" -version 2>&1 || true)"
jre_ver_line="$(printf '%s\n' "$jre_out" | awk 'NR==1 {print; exit}')"
tlc_out="$(env -i PATH=/usr/bin:/bin "$FOUND_JAVA" -cp "$STAGED_JAR" tlc2.TLC 2>&1 || true)"
tlc_ver_line="$(printf '%s\n' "$tlc_out" | awk '/^TLC2 Version/ {print; exit}')"
if [ -z "$jre_ver_line" ] || [ -z "$tlc_ver_line" ]; then
  echo "ERROR: staged toolchain failed smoke execution" >&2
  exit 1
fi

java_bin_sha256="$(sha256_of "$FOUND_JAVA")"
libjvm_sha256="$(sha256_of "$FOUND_LIBJVM")"

cat > "$TMP_WORK/VERSIONS.txt.new" <<EOF
JRE_RELEASE=$JRE_RELEASE
JRE_URL=$JRE_URL
JRE_VERSION=$jre_ver_line
DIST_JRE_ARCHIVE=$JRE_TAR_NAME
DIST_JRE_SHA256=$JRE_TAR_SHA256
JAVA_BIN_SHA256=$java_bin_sha256
LIBJVM_SHA256=$libjvm_sha256
TLA_JAR_RELEASE=$TLA_JAR_TAG
TLA_JAR_URL=$TLA_JAR_URL
TLA2TOOLS_VERSION=$tlc_ver_line
DIST_JAR_SHA1=$TLA_JAR_SHA1
DIST_JAR_SHA256=$TLA_JAR_SHA256
TLA_JAR_SHA256=$TLA_JAR_SHA256
EOF

mkdir -p "$STORE_DIST_DIR"
cp "$STAGED_JAR" "$TMP_WORK/$TLA_JAR_NAME.cache"
mv -f "$TMP_WORK/$TLA_JAR_NAME.cache" "$DIST_JAR"
cp "$STAGED_JRE" "$TMP_WORK/$JRE_TAR_NAME.cache"
mv -f "$TMP_WORK/$JRE_TAR_NAME.cache" "$DIST_JRE"

# Stage and verify ALL backups in TMP_WORK BEFORE touching live JRE/JAR/VERSIONS.txt.
if [ -f "$JAR_DEST" ]; then
  orig_jar_sha="$(sha256_of "$JAR_DEST")"
  JAR_BACKUP_CAND="$TMP_WORK/tla2tools.jar.old"
  if ! cp -p "$JAR_DEST" "$JAR_BACKUP_CAND"; then
    echo "ERROR: failed to back up existing $JAR_DEST; original installation left untouched" >&2
    exit 1
  fi
  if [ "$(sha256_of "$JAR_BACKUP_CAND")" != "$orig_jar_sha" ]; then
    echo "ERROR: backup checksum mismatch for $JAR_DEST; original installation left untouched" >&2
    exit 1
  fi
  JAR_BACKUP="$JAR_BACKUP_CAND"
  HAD_JAR=1
fi
if [ -f "$VERSIONS_FILE" ]; then
  orig_ver_sha="$(sha256_of "$VERSIONS_FILE")"
  VERSIONS_BACKUP_CAND="$TMP_WORK/VERSIONS.txt.old"
  if ! cp -p "$VERSIONS_FILE" "$VERSIONS_BACKUP_CAND"; then
    echo "ERROR: failed to back up existing $VERSIONS_FILE; original installation left untouched" >&2
    exit 1
  fi
  if [ "$(sha256_of "$VERSIONS_BACKUP_CAND")" != "$orig_ver_sha" ]; then
    echo "ERROR: backup checksum mismatch for $VERSIONS_FILE; original installation left untouched" >&2
    exit 1
  fi
  VERSIONS_BACKUP="$VERSIONS_BACKUP_CAND"
  HAD_VERSIONS=1
fi
if [ -d "$JRE_DIR" ]; then
  HAD_JRE=1
  JRE_BACKUP="$TMP_WORK/jre.old"
fi

REPLACE_IN_PROGRESS=1
if [ "$HAD_JRE" -eq 1 ]; then
  mv "$JRE_DIR" "$JRE_BACKUP"
  JRE_OLD_MOVED=1
fi
mv "$extracted_root" "$JRE_DIR"
NEW_JRE_PLACED=1
mv -f "$STAGED_JAR" "$JAR_DEST"
NEW_JAR_PLACED=1
mv -f "$TMP_WORK/VERSIONS.txt.new" "$VERSIONS_FILE"
NEW_VERSIONS_PLACED=1
REPLACE_COMMITTED=1

echo "Installed TLA+ toolchain at $TLA_HOME"
cat "$VERSIONS_FILE"
