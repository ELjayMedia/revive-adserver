#!/usr/bin/env bash
#
# EljayMedia: upgrade the Revive Adserver install at ads.eljaymedia.com
# ---------------------------------------------------------------------
# Follows Revive's official upgrade procedure:
#   1. check PHP and extensions for the target version
#   2. back up the database and the whole install folder
#   3. unpack the official release next to the live install
#   4. carry over config, plugins (incl. the EljayMedia theme) and images
#   5. swap folders (old one kept as <dir>.pre-<version>)
# Then you open /www/admin/ and run the upgrade wizard.
#
# Default is a dry run: it only checks and prints the plan.
#
# Usage:
#   sudo bash upgrade-revive.sh --dir /var/www/ads                 # dry run
#   sudo bash upgrade-revive.sh --dir /var/www/ads --apply         # do it
#
# Options:
#   --dir PATH        Revive install folder (the one holding www/ and var/)
#   --version X.Y.Z   target version (default 6.1.0)
#   --tarball PATH    use an already-downloaded release tarball
#   --web-user USER   owner for writable folders (default: owner of DIR/var)
#   --backup-dir PATH where backups go (default /root/revive-backups)
#   --apply           actually make changes
#
# Rollback (if the wizard fails):
#   mv DIR DIR.failed && mv DIR.pre-VERSION DIR
#   restore the database from the .sql(.gz) file printed at the end

set -euo pipefail

VERSION="6.1.0"
DIR=""
TARBALL=""
WEB_USER=""
BACKUP_ROOT="/root/revive-backups"
APPLY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --dir) DIR="${2%/}"; shift 2 ;;
        --version) VERSION="$2"; shift 2 ;;
        --tarball) TARBALL="$2"; shift 2 ;;
        --web-user) WEB_USER="$2"; shift 2 ;;
        --backup-dir) BACKUP_ROOT="${2%/}"; shift 2 ;;
        --apply) APPLY=1; shift ;;
        -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '  [ok]   %s\n' "$*"; }
warn() { printf '  [warn] %s\n' "$*"; }
die()  { printf '  [FAIL] %s\n' "$*" >&2; exit 1; }
run()  { if [ "$APPLY" = 1 ]; then "$@"; else printf '  would run: %s\n' "$*"; fi; }

[ -n "$DIR" ] || die "Pass --dir /path/to/revive (the folder that holds www/ and var/)."
[ -f "$DIR/constants.php" ] && [ -d "$DIR/var" ] || die "$DIR does not look like a Revive install."

# ---------------------------------------------------------------- versions
say "Versions"
CURRENT=$(grep -m1 "define('VERSION'" "$DIR/constants.php" | sed -E "s/.*'VERSION', *'([^']+)'.*/\1/")
ok "installed: $CURRENT   target: $VERSION"
if [ "$(printf '%s\n%s\n' "$CURRENT" "$VERSION" | sort -V | tail -1)" = "$CURRENT" ]; then
    die "Installed version $CURRENT is not older than $VERSION. Nothing to do."
fi

# ---------------------------------------------------------------- PHP
say "PHP"
case "$VERSION" in
    6.1.*|6.[2-9].*|[7-9].*) MIN_PHP="8.2.35" ;;
    *) MIN_PHP="8.1.0" ;;
esac
command -v php >/dev/null || die "php not found on PATH."
PHPV=$(php -r 'echo PHP_VERSION;')
if [ "$(printf '%s\n%s\n' "$MIN_PHP" "$PHPV" | sort -V | head -1)" = "$MIN_PHP" ]; then
    ok "PHP $PHPV (needs $MIN_PHP+)"
else
    die "PHP $PHPV is too old; Revive $VERSION needs $MIN_PHP+. Upgrade PHP (CLI and the web server's PHP-FPM/mod_php) first."
fi
warn "This is the command-line PHP. Make sure the web server runs the same version (check Configuration > System info in Revive)."
for ext in intl json mbstring xml zip gd; do
    php -m | grep -qi "^$ext\$" && ok "ext-$ext" || warn "ext-$ext not loaded (needed or recommended)"
done

# ---------------------------------------------------------------- config
say "Configuration"
mapfile -t CONFS < <(ls "$DIR"/var/*.conf.php 2>/dev/null | grep -v '/default.conf.php$' || true)
[ "${#CONFS[@]}" -gt 0 ] || die "No var/*.conf.php found in $DIR."
CONF=""
for c in "${CONFS[@]}"; do
    if php -r '$c=@parse_ini_file($argv[1],true); exit(empty($c["database"]["name"])?1:0);' "$c"; then CONF="$c"; break; fi
done
[ -n "$CONF" ] || die "None of the config files has a [database] section."
ok "config: $CONF"
dbval() { php -r '$c=parse_ini_file($argv[1],true); echo $c["database"][$argv[2]] ?? "";' "$CONF" "$1"; }
DB_TYPE=$(dbval type); DB_HOST=$(dbval host); DB_PORT=$(dbval port)
DB_USER=$(dbval username); DB_NAME=$(dbval name); DB_SOCK=$(dbval socket)
ok "database: $DB_TYPE '$DB_NAME' on ${DB_HOST:-localhost}${DB_PORT:+:$DB_PORT} as $DB_USER"

[ -n "$WEB_USER" ] || WEB_USER=$(stat -c '%U' "$DIR/var")
ok "web user: $WEB_USER"

# ---------------------------------------------------------------- tarball
say "Release package"
WORK=$(mktemp -d /tmp/revive-upgrade.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
if [ -z "$TARBALL" ]; then
    URL="https://download.revive-adserver.com/revive-adserver-$VERSION.tar.gz"
    ok "downloading $URL"
    curl -fSL --retry 3 -o "$WORK/revive.tar.gz" "$URL" \
        || die "Download failed. Get revive-adserver-$VERSION.tar.gz from https://www.revive-adserver.com/download/ and pass --tarball."
    TARBALL="$WORK/revive.tar.gz"
fi
[ -f "$TARBALL" ] || die "Tarball not found: $TARBALL"
mkdir "$WORK/new"
tar xzf "$TARBALL" -C "$WORK/new"
NEW=$(dirname "$(find "$WORK/new" -maxdepth 2 -name constants.php | head -1)")
[ -f "$NEW/constants.php" ] || die "Tarball does not contain a Revive release."
PKGV=$(grep -m1 "define('VERSION'" "$NEW/constants.php" | sed -E "s/.*'VERSION', *'([^']+)'.*/\1/")
[ "$PKGV" = "$VERSION" ] || die "Tarball is version $PKGV, expected $VERSION."
ok "package is Revive $PKGV"

# ---------------------------------------------------------------- plan
STAMP=$(date +%Y%m%d-%H%M%S)
BK="$BACKUP_ROOT/$STAMP-from-$CURRENT"
OLD="$DIR.pre-$VERSION"
STAGE="$DIR.new-$VERSION"
[ ! -e "$OLD" ] || die "$OLD already exists. Move it away first."
[ ! -e "$STAGE" ] || die "$STAGE already exists. Move it away first."

say "Plan ($([ "$APPLY" = 1 ] && echo APPLYING || echo 'dry run: nothing will change'))"
echo "  1. back up database '$DB_NAME' and $DIR to $BK"
echo "  2. stage Revive $VERSION in $STAGE"
echo "  3. copy config, plugins (incl. EljayMedia theme) and uploaded images into it"
echo "  4. swap: $DIR -> $OLD, $STAGE -> $DIR"
echo "  5. you run the upgrade wizard at https://ads.eljaymedia.com/www/admin/"

# ---------------------------------------------------------------- backup
say "1. Backup"
run mkdir -p "$BK"
run chmod 700 "$BK"
if [ "$APPLY" = 1 ]; then
    DB_PASS=$(dbval password)
    case "$DB_TYPE" in
        mysql|mysqli)
            command -v mysqldump >/dev/null || die "mysqldump not found."
            CNF="$WORK/my.cnf"; umask 077
            { echo "[client]"; echo "user=$DB_USER"; echo "password=$DB_PASS"
              [ -n "$DB_SOCK" ] && echo "socket=$DB_SOCK" || echo "host=${DB_HOST:-localhost}"
              [ -n "$DB_PORT" ] && echo "port=$DB_PORT"; } > "$CNF"
            mysqldump --defaults-extra-file="$CNF" --single-transaction --quick --routines "$DB_NAME" | gzip > "$BK/database.sql.gz" \
                || die "mysqldump failed (check the database credentials in $CONF). Nothing was changed."
            ;;
        pgsql)
            command -v pg_dump >/dev/null || die "pg_dump not found."
            PGPASSWORD="$DB_PASS" pg_dump -h "${DB_HOST:-localhost}" ${DB_PORT:+-p "$DB_PORT"} -U "$DB_USER" "$DB_NAME" | gzip > "$BK/database.sql.gz" \
                || die "pg_dump failed (check the database credentials in $CONF). Nothing was changed."
            ;;
        *) die "Unknown database type '$DB_TYPE'." ;;
    esac
    [ -s "$BK/database.sql.gz" ] && gzip -t "$BK/database.sql.gz" || die "Database backup is empty or corrupt. Stopping before any change."
    ok "database: $BK/database.sql.gz ($(du -h "$BK/database.sql.gz" | cut -f1))"
    tar czf "$BK/files.tar.gz" -C "$(dirname "$DIR")" "$(basename "$DIR")"
    ok "files: $BK/files.tar.gz ($(du -h "$BK/files.tar.gz" | cut -f1))"
fi

# ---------------------------------------------------------------- stage
say "2-3. Stage new version and carry over your data"
run cp -a "$NEW" "$STAGE"
# config (all *.conf.php, keeps the new default.conf.php from the release)
for c in "$DIR"/var/*.conf.php; do
    [ "$(basename "$c")" = "default.conf.php" ] && continue
    run cp -a "$c" "$STAGE/var/"
done
# installed plugins: code, admin assets (EljayMedia theme lives here) and plugin data
[ -d "$DIR/plugins" ]             && run cp -a "$DIR/plugins/." "$STAGE/plugins/"
[ -d "$DIR/www/admin/plugins" ]   && run cp -a "$DIR/www/admin/plugins/." "$STAGE/www/admin/plugins/"
[ -d "$DIR/var/plugins" ]         && run cp -a "$DIR/var/plugins/." "$STAGE/var/plugins/"
# uploaded banners (only if stored on disk)
[ -d "$DIR/www/images" ]          && run cp -a "$DIR/www/images/." "$STAGE/www/images/"
# installed marker so the wizard runs in upgrade mode
[ -f "$DIR/var/INSTALLED" ]       && run cp -a "$DIR/var/INSTALLED" "$STAGE/var/"
# web-server config files placed in the install root
for f in .htaccess .user.ini php.ini; do
    [ -f "$DIR/$f" ] && run cp -a "$DIR/$f" "$STAGE/$f"
done
if [ -d "$DIR/www/admin/plugins/emAdminTheme" ]; then
    ok "EljayMedia theme found and carried over"
else
    warn "EljayMedia theme is not installed on this server yet (install the zip from Plugins after the upgrade)"
fi
run chown -R "$WEB_USER:" "$STAGE/var" "$STAGE/plugins" "$STAGE/www/admin/plugins" "$STAGE/www/images"

# ---------------------------------------------------------------- swap
say "4. Swap"
run mv "$DIR" "$OLD"
run mv "$STAGE" "$DIR"

say "Done"
if [ "$APPLY" = 1 ]; then
    echo "  Now open https://ads.eljaymedia.com/www/admin/ and follow the upgrade wizard."
    echo "  Old install kept at: $OLD"
    echo "  Backups:             $BK"
    echo "  Rollback:            mv $DIR $DIR.failed && mv $OLD $DIR  (then restore $BK/database.sql.gz)"
else
    echo "  Dry run finished. Re-run with --apply to perform the upgrade."
fi
