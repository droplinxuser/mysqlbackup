#!/bin/bash
# --------------------------------------------------------------------------------
# mysqlbkup
# (c) Nathan Nobbe 2014
# http://quickshiftin.com
# quickshiftin@gmail.com
#
# A simple MySQL backup script in BASH.
#
# All it does is loop over every database and create a backup
# file.  Every database has its own direcotry beneath the root
# backup directory, $BACKUP_DIR.
#
# We're using gzip compression by default on each backup file and
# labeling backup files by date.  The number of backup files
# per db is controlled by $MAX_BACKUPS.
#
# The script is intended to be run by a cron job.  It echos
# messages to STDOUT which can be redirecte to a file for
# simple logging. 
#
# Some configuration options are supported. Read about them in the README.md file
#
# Failure handling: each dump is written to a hidden ".<name>.part" file in the
# database's directory, checked (the pipeline's exit codes, a full decompress,
# and mysqldump's closing "-- Dump completed" line), and only then renamed to
# its final name.  Old backups are pruned only after a new one has passed that
# check.  A failed dump leaves the existing backups untouched, prints an ERROR
# line on STDERR and makes the script exit non-zero.
# --------------------------------------------------------------------------------

# Fail a pipeline when any command in it fails, not only the last one.
set -o pipefail

# mysql server info ------------------------------------------
# MYSQLBKUP_CONFIG selects another configuration file (used for testing).
CONFIG_FILE=${MYSQLBKUP_CONFIG:-/etc/mysqlbkup.config}
if [ -e "$CONFIG_FILE" ]; then
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"
fi

if [ -z "$DEFAULTS_FILE" ]; then
    echo 'mysql configuration file (DEFAULTS_FILE) not set in configuration.' 1>&2
    exit 1
fi

if [ -z "$BACKUP_DIR" ]; then
    echo 'Backup directory not set in configuration.' 1>&2
    exit 3
fi

if [ -z "$MAX_BACKUPS" ]; then
    echo 'Max backups not configured.' 1>&2
    exit 4
fi

if [ ! -d "$BACKUP_DIR" ]; then
    echo "Backup directory $BACKUP_DIR does not exist." 1>&2
    exit 5
fi

if [ ! -e $DEFAULTS_FILE ]; then
    echo "DEFAULTS_FILE ($DEFAULTS_FILE) does not exist" 1>&2
    exit 6
fi

if ! grep -Fxq "[mysql]" $DEFAULTS_FILE; then
    echo "DEFAULTS_FILE ($DEFAULTS_FILE) missing [mysql] block" 1>&2
    exit 7
fi

if ! grep -Fxq "[mysqldump]" $DEFAULTS_FILE; then
    echo "DEFAULTS_FILE ($DEFAULTS_FILE) missing [mysqldump] block" 1>&2
    exit 8
fi

if ! (stat -c "%a" $DEFAULTS_FILE | grep -xq ".00"); then
    echo "DEFAULTS_FILE ($DEFAULTS_FILE) needs secure file permissions" 1>&2
    exit 9
fi

# First command line arg indicates dry mode meaning don't actually run mysqldump
DRY_MODE=0
if [ -n "$1" -a "$1" == 'dry' ]; then
    DRY_MODE=1
fi

# Check for external dependencies, bail with an error message if any are missing
for program in date $BKUP_BIN df grep head hostname ls mv mysql mysqldump rm stat tail tr wc
do
    which $program 1>/dev/null 2>/dev/null
    if [ $? -gt 0 ]; then
        echo "External dependency $program not found or not in $PATH" 1>&2
        exit 6
    fi
done

# Exit status of the whole run: 0 only when every database was backed up cleanly
status=0

# Report a problem on STDERR (the cron job sends it to the error log) and
# remember that this run must exit non-zero.
error() {
    echo "ERROR: $(date '+%F %T') $*" 1>&2
    status=1
}

# Newest-first list of the finished backups of one database (hidden .part
# files never match the glob).
list_backups() {
    ls -1t "$1"/*."$BKUP_EXT" 2>/dev/null
}

# Delete the oldest finished backups of one database so that at most $2 remain.
prune_backups() {
    local dir="$1" keep="$2" old
    list_backups "$dir" | tail -n +"$((keep + 1))" | while IFS= read -r old; do
        echo "Nuking file $old"
        rm -f -- "$old"
    done
}

# the date is used for backup file names
date=$(date +"%m-%d_%I-%M-%S_%p")
if [ ! -z $DATE_FORMAT ]; then
    date=$(date "$DATE_FORMAT")
fi

# get the list of dbs to backup, may as well just hit them all..
if ! dbs=$(echo 'show databases' | mysql --defaults-file=$DEFAULTS_FILE ); then
    echo "ERROR: $(date '+%F %T') could not list the databases (mysql failed); no backup was made" 1>&2
    exit 10
fi

# Apply default filters
db_filter='Database information_schema performance_schema mysql'
if [ ${#DB_EXCLUDE_FILTER} -gt 0 ]; then
    db_filter="$db_filter ${DB_EXCLUDE_FILTER}"
fi

echo "== Running $0 on $(hostname) - $date =="; echo

# loop over the list of databases
for db in $dbs
do
    # Check to see if the current database should be skipped
    skip='';
    for filter in $db_filter; do
        real_filter="${filter:1}"

        # default to bash pattern matching
        # with support for regular expression matching instead
        match_type='='
        if [ "${filter:0:1}" == '~' ]; then
            match_type='=~'
        fi

        # Evalute the matching expression such that metacharacters like * are
        # treated appropriately instead of literally
        # @note If you know a way to do this without invoking the shell again please make this better!
        #       This was the only way I could figure out how to do it with my skill level in BASH.
        cmd='if [[ "'"$db"'" '"$match_type"' '"$filter"' ]]; then echo skip; fi;';
        skip=$(bash -c "$cmd");

        # Skip this database if
        if [ "$skip" == skip ]; then
            continue 2;
        fi
    done;

    backupDir="$BACKUP_DIR/$db"    # full path to the backup dir for $db
    backupFile="$date-$db.sql.$BKUP_EXT"  # filename of backup for $db & $date
    partFile="$backupDir/.$backupFile.part"  # work file; renamed once verified

    echo "Backing up $db into $backupDir"

    # each db gets its own directory
    if [ ! -d "$backupDir" ]; then
        # create the backup dir for $db if it doesn't exist
        echo "Creating directory $backupDir"
        if ! mkdir -p "$backupDir"; then
            error "$db: could not create $backupDir"
            continue
        fi
    fi

    # create the backup for $db
    echo "Running: mysqldump --defaults-file=$DEFAULTS_FILE $db | $BKUP_BIN > $backupDir/$backupFile"

    # Skip actual call to mysqldump in DRY mode
    if [ $DRY_MODE -eq 1 ]; then
        continue;
    fi

    # Remove work files left by an interrupted earlier run.
    rm -f -- "$backupDir"/.*."$BKUP_EXT".part

    # Make room first only when the disk cannot hold one more dump the size of
    # the newest one (plus 10%): then drop the oldest backups, never the newest.
    newest=$(list_backups "$backupDir" | head -n 1)
    if [ -n "$newest" ]; then
        need=$(( $(stat -c %s -- "$newest") * 11 / 10 ))
        avail=$(df -P -B1 -- "$backupDir" | tail -n 1 | tr -s ' ' | cut -d' ' -f4)
        count=$(list_backups "$backupDir" | wc -l)
        while [ "$avail" -lt "$need" ] && [ "$count" -gt 1 ]; do
            echo "Low disk space ($avail bytes free, $need needed): removing the oldest backup first"
            prune_backups "$backupDir" "$((count - 1))"
            avail=$(df -P -B1 -- "$backupDir" | tail -n 1 | tr -s ' ' | cut -d' ' -f4)
            count=$(list_backups "$backupDir" | wc -l)
        done
    fi

    mysqldump --defaults-file=$DEFAULTS_FILE "$db" | $BKUP_BIN > "$partFile"
    pipe=("${PIPESTATUS[@]}")
    dump_rc=${pipe[0]}
    compress_rc=${pipe[1]:-1}

    # Read the whole file back: this proves it decompresses, and its last
    # bytes must hold mysqldump's "-- Dump completed" footer (absent when the
    # dump was cut short).
    tail_bytes=$($BKUP_BIN -dc "$partFile" | tail -c 512)
    verify_rc=$?
    complete=0
    if [ $verify_rc -eq 0 ] && printf '%s' "$tail_bytes" | grep -q -- '-- Dump completed'; then
        complete=1
    fi

    if [ "$compress_rc" -ne 0 ] || [ $complete -ne 1 ]; then
        error "$db: backup FAILED (mysqldump exit $dump_rc, $BKUP_BIN exit $compress_rc, read-back exit $verify_rc, footer $( [ $complete -eq 1 ] && echo found || echo missing )); the incomplete file was removed and the existing backups were kept"
        rm -f -- "$partFile"
        echo
        continue
    fi

    if [ "$dump_rc" -ne 0 ]; then
        # With the "force" option mysqldump carries on past errors (for
        # example one unreadable table), finishes the dump and exits non-zero.
        # Keep that dump, since it is complete apart from what mysqldump
        # reported above, but flag the run.
        error "$db: mysqldump exited $dump_rc but finished the dump; kept it, check the errors above"
    fi

    if ! mv -f -- "$partFile" "$backupDir/$backupFile"; then
        error "$db: could not rename $partFile to $backupFile"
        rm -f -- "$partFile"
        echo
        continue
    fi
    echo "Verified $backupDir/$backupFile ($(stat -c %s -- "$backupDir/$backupFile") bytes)"

    # Only now that a good new backup exists, drop the ones beyond $MAX_BACKUPS.
    prune_backups "$backupDir" "$MAX_BACKUPS"
    echo
done

echo "Finished running - $date (exit status $status)"; echo
exit $status
