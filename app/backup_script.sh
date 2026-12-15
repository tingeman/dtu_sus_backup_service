#!/bin/sh

# Configuration file path (where we will mount the list of source/destination folders)
CONFIG_FILE="${1:-/backup/backup_folders.conf}"

# Check if the configuration file exists
if [ ! -f "$CONFIG_FILE" ]; then
  echo "Configuration file not found: $CONFIG_FILE"
  exit 1
fi

# Get the current timestamp (used for tarball filenames)
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# Get the directory of the script
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# List of sentinel files, one per mounted share (override with SENTINEL_FILE for tests)
SENTINEL_FILE="${SENTINEL_FILE:-/backup/sentinels.conf}"

# Run rsync from <src> to <dst> with optional extra rsync arguments (filter rules):
#   run_rsync <src> <dst> [rsync args...]
# Exit code 24 (some source files vanished during the transfer, e.g. a temporary file that
# was renamed) is logged as a warning and the run continues; the next run copies them.
# Any other error stops the run. Called from the main shell (the loop below reads from a
# redirect, not a pipe), so exit really ends the script.
run_rsync() {
  RSYNC_SRC="$1"; RSYNC_DST="$2"; shift 2
  RSYNC_RC=0
  rsync -a --chmod=Dugo=rwx,Fugo=rw "$@" "$RSYNC_SRC/" "$RSYNC_DST/" || RSYNC_RC=$?
  case $RSYNC_RC in
    0) ;;
    24) echo "WARNING: rsync: some source files vanished during the transfer (exit 24), from $RSYNC_SRC to $RSYNC_DST; the next run copies them" ;;
    *) echo "Rsync failed (exit $RSYNC_RC)"; exit 1 ;;
  esac
}

# Carriage return, stripped from the job fields so CRLF files work (as in selftest.sh)
CR=$(printf '\r')

# Read the operation and its arguments from the configuration file
while IFS=" " read -r OPERATION _ ARG1 _ ARG2 OPTS; do
  OPERATION="${OPERATION%"$CR"}"; ARG1="${ARG1%"$CR"}"; ARG2="${ARG2%"$CR"}"; OPTS="${OPTS%"$CR"}"

  # Ignore lines starting with #
  if [ "${OPERATION#\#}" != "$OPERATION" ]; then
    continue
  fi

  # Ignore blank lines
  if [ -z "$OPERATION" ] && [ -z "$ARG1" ] && [ -z "$ARG2" ]; then
    continue
  fi

  # Refuse to run any job (and write nothing) if a mounted share is missing. Checked before
  # every job; cron jobs get no environment variables, so the list is read from a file.
  "$SCRIPT_DIR/check_sentinels.sh" "$SENTINEL_FILE" || {
    echo "Sentinel check failed, no further jobs will run (stopped before: $OPERATION $ARG1 $ARG2)"
    exit 1
  }

  # ==========================================================================
  # == Handle the different operations: COPY, TAR, RSYNC, PURGE             ==
  # ==========================================================================

  # Handle all other cases than PURGE first
  if [ "$OPERATION" != "PURGE" ]; then
    
    # ===== Handle the COPY, TAR, and RSYNC operations =====

    # Check if the line conforms to the expected layout
    if [ -z "$OPERATION" ] || [ -z "$ARG1" ] || [ -z "$ARG2" ]; then
      echo "Warning: Line does not conform to the expected layout: $OPERATION $ARG1 $ARG2"
      continue
    fi

    # Ensure source directory exists
    if [ ! -d "$ARG1" ]; then
      echo "Source directory not found: $ARG1"
      continue
    fi

    # Ensure the destination directory exists on the network drive
    DEST_PATH="$ARG2"
    mkdir -p "$DEST_PATH" || { echo "Failed to create destination directory: $DEST_PATH"; exit 1; }

    # Perform the operation based on the flag
    case $OPERATION in
      COPY)
        echo "Copying from $ARG1 to $DEST_PATH"
        cp -r "$ARG1"/* "$DEST_PATH/" || { echo "Copy failed"; exit 1; }
        ;;
      TAR)
        TAR_BASE="$(basename "$ARG1")"
        # Remove stale <name>_<timestamp>.tar.gz.partial files of this source (left by a killed
        # run; PURGE ignores .partial). Other names and final tarballs are not touched.
        # The -e test skips the literal pattern when nothing matches.
        for STALE in "$DEST_PATH/$TAR_BASE"_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz.partial; do
          [ -e "$STALE" ] || continue
          rm -f "$STALE" && echo "Removed stale partial tarball: $STALE"
        done
        TAR_FILENAME="$DEST_PATH/${TAR_BASE}_$TIMESTAMP.tar.gz"
        echo "Creating tarball from $ARG1 to $TAR_FILENAME"
        tar_rc=0
        # Written as <name>.partial and renamed when done, so readers never see a half-written
        # tarball under its final name.
        tar -czf "$TAR_FILENAME.partial" -C "$ARG1" . || tar_rc=$?
        # GNU tar exit 1 means some files changed while being read (e.g. a live database
        # directory): the archive is written but may not be consistent. Log a warning and
        # continue; any other non-zero exit code stops the run.
        if [ "$tar_rc" -ne 0 ] && [ "$tar_rc" -ne 1 ]; then
          rm -f "$TAR_FILENAME.partial"
          echo "Tarball creation failed (exit $tar_rc)"
          exit 1
        fi
        mv "$TAR_FILENAME.partial" "$TAR_FILENAME" || { echo "Failed to rename $TAR_FILENAME.partial to $TAR_FILENAME"; exit 1; }
        if [ "$tar_rc" -eq 1 ]; then
          echo "WARNING: tar: files changed while being read (exit 1), from $ARG1 to $TAR_FILENAME; the tarball is kept but may not be consistent"
        fi
        ;;
      RSYNC)
        # Options after TO <dst>, in any order, each at most once:
        #   MIRROR        add --delete (opt-in exact mirror, limited to this destination)
        #   ONLY <glob>   copy only top-level files matching the glob
        # set -f: the glob token must not be expanded by the shell.
        MIRROR_OPT=""; ONLY_OPT=""; OPT_BAD=""; GLOB=""
        set -f
        # shellcheck disable=SC2086
        set -- $OPTS
        set +f
        while [ $# -gt 0 ]; do
          case "$1" in
            MIRROR)
              if [ -n "$MIRROR_OPT" ]; then OPT_BAD="duplicate option MIRROR"; break; fi
              MIRROR_OPT=1; shift ;;
            ONLY)
              if [ -n "$ONLY_OPT" ]; then OPT_BAD="duplicate option ONLY"; break; fi
              if [ $# -lt 2 ]; then OPT_BAD="ONLY without a glob"; break; fi
              ONLY_OPT=1; GLOB="$2"; shift 2 ;;
            *) OPT_BAD="unknown RSYNC option '$1'"; break ;;
          esac
        done
        if [ -n "$OPT_BAD" ]; then
          echo "Warning: $OPT_BAD (expected MIRROR and/or ONLY <glob>), line skipped: $OPERATION $ARG1 $ARG2 $OPTS"
          continue
        fi
        # The sentinel check before every job is the guard against mirroring an unmounted
        # (empty) share: it stops the run before --delete could empty the destination.
        # Plain MIRROR also adds --delete-excluded, so hidden and *.partial files already at
        # the destination (e.g. rsync temp files of a killed run) are removed. ONLY ... MIRROR
        # must not get it: every non-matching file would be deleted.
        DELETE_OPT=""
        [ -n "$MIRROR_OPT" ] && DELETE_OPT="--delete"
        DELETE_PLAIN_OPT="$DELETE_OPT"
        [ -n "$MIRROR_OPT" ] && [ -z "$ONLY_OPT" ] && DELETE_PLAIN_OPT="--delete --delete-excluded"
        if [ -z "$ONLY_OPT" ]; then
          # Never copy hidden files or folders, or *.partial files, at any depth: these are
          # temporary files of the writers (e.g. .<name>.part, rsync's .<name>.XXXXXX).
          # Without MIRROR nothing is deleted; with MIRROR, --delete-excluded also removes
          # excluded (hidden, *.partial) files at the destination.
          echo "Synchronizing (rsync) from $ARG1 to $DEST_PATH${MIRROR_OPT:+ (mirror, with delete)}"
          # shellcheck disable=SC2086
          run_rsync "$ARG1" "$DEST_PATH" $DELETE_PLAIN_OPT --exclude='.*' --exclude='*.partial'
        else
          # Copy only top-level files matching the glob; never *.partial or dot files,
          # and no subdirectories. The first matching rule wins, so order matters.
          # With --delete only top-level files matching the glob are removed at the
          # destination (the filter rules protect everything else).
          GLOB="${GLOB%\'}"; GLOB="${GLOB#\'}"
          GLOB="${GLOB%\"}"; GLOB="${GLOB#\"}"
          case "$GLOB" in
            ""|*/*|*" "*)
              echo "Warning: invalid ONLY pattern (empty, or contains / or space): $OPTS"
              continue
              ;;
          esac
          echo "Synchronizing (rsync) from $ARG1 to $DEST_PATH, only top-level files matching $GLOB${MIRROR_OPT:+ (mirror, with delete)}"
          # shellcheck disable=SC2086
          run_rsync "$ARG1" "$DEST_PATH" $DELETE_OPT \
            --exclude='/*.partial' --exclude='/.*' \
            --include="/$GLOB" --exclude='*'
        fi
        ;;
      *)
        echo "Invalid operation specified: $OPERATION"
        ;;
    esac

    continue
  
  elif [ "$OPERATION" = "PURGE" ]; then

    # ===== Handle the PURGE operation =====

    # Check if the line conforms to the expected layout
    if [ -z "$OPERATION" ] || [ -z "$ARG1" ] || [ -z "$ARG2" ]; then
      echo "Warning: Line does not conform to the expected layout: $OPERATION $ARG1 $ARG2"
      continue
    fi

    # Ensure directory exists
    if [ ! -d "$ARG1" ]; then
      echo "Purge directory not found: $ARG1"
      continue
    fi

    # Check if the retention policy configuraton file exists
    if [ ! -f "$ARG2" ]; then
      echo "Retention policy file not found: $ARG2"
      continue
    fi

    # Perform the operation based on the flag
    echo "Purging files in $ARG1 using retention policy from $ARG2"
    python "$SCRIPT_DIR/apply_retention_policy.py" "$ARG1" "$ARG2" || {
        echo "Purge failed"
        exit 1
    }
    #python ./apply_retention_policy.py --dry_run "$ARG1" "$ARG2" || { echo "Purge failed"; exit 1; }
  fi

done < "$CONFIG_FILE" || { echo "Failed to read configuration file: $CONFIG_FILE"; exit 1; }
