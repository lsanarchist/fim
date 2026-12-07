#!/bin/bash
# Complete walkthrough for the project defense, on the deployed server (after
# deploy/install.sh). Shows what is installed, why, and how FIM reacts to attacks.
#   sudo scripts/obhajoba.sh             pauses before every step (Enter = next)
#   sudo scripts/obhajoba.sh --fast      no pauses
#   sudo scripts/obhajoba.sh --no-tests  skip cargo test
# The website is restored on exit, also after Ctrl+C.
set -u

CFG=/etc/fim/config.json
FIM=/usr/local/bin/fim
SITE=/var/www/fim
LOG=/var/log/fim/fim.log
DB=/var/lib/fim/baseline.db
REPO=$(cd "$(dirname "$0")/.." && pwd)
FAST=0
TESTS=1
for a in "$@"; do
    case $a in
        --fast) FAST=1 ;;
        --no-tests) TESTS=0 ;;
        *) echo "Usage: sudo $0 [--fast] [--no-tests]" >&2; exit 2 ;;
    esac
done

if [ -t 1 ]; then
    B=$'\e[1m' D=$'\e[2m' R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' C=$'\e[36m' N=$'\e[0m'
else
    B= D= R= G= Y= C= N=
fi

# ---------- helpers ----------
STEP=0
step() {
    STEP=$((STEP + 1))
    printf '\n%s══════ %d. %s ══════%s\n' "$B$C" "$STEP" "$1" "$N"
    shift
    for line in "$@"; do printf '%s  %s%s\n' "$D" "$line" "$N"; done
}
pause() {
    [ "$FAST" = 1 ] || [ ! -t 0 ] && return
    printf '%s  [Enter = ďalej]%s ' "$D" "$N"
    read -r _
}
# Prints the command, then runs it.
run() {
    printf '%s$ %s%s\n' "$Y" "$*" "$N"
    eval "$@"
}
colorize() {
    sed -e "s/ INCIDENT / ${R}INCIDENT${N} /" -e "s/ RECOVERED / ${G}RECOVERED${N} /" \
        -e "s/ ALERT_SENT / ${C}ALERT_SENT${N} /" -e "s/ ALERT_FAILED / ${R}ALERT_FAILED${N} /" \
        -e "s/ ACCEPTED / ${Y}ACCEPTED${N} /" -e "s/ PAGE_UPDATED / ${G}PAGE_UPDATED${N} /"
}
mark() { MARK=$(wc -l < "$LOG"); }
new_lines() { tail -n +"$((MARK + 1))" "$LOG"; }
show_new() {
    echo "--- nové riadky v $LOG:"
    new_lines | colorize
}
# Waits until fim.service has logged COUNT lines matching PATTERN since mark.
wait_for() {
    local pattern=$1 count=${2:-1} limit=$((INTERVAL * 3 + 10)) t=0
    printf '%s  (čakám na fim.service: %s)%s' "$D" "$pattern" "$N"
    while [ "$(new_lines | grep -cE "$pattern")" -lt "$count" ]; do
        sleep 1
        t=$((t + 1))
        printf '.'
        [ "$t" -ge "$limit" ] && { printf ' %stimeout%s\n' "$R" "$N"; return 1; }
    done
    echo " ${t}s"
    # the alert is sent in the same cycle, right after the log line
    local a=0
    while ! new_lines | grep -qE 'ALERT_(SENT|FAILED)' && [ "$a" -lt 10 ]; do sleep 1; a=$((a + 1)); done
    sleep 1
}
check() {
    runuser -u fim -- "$FIM" "$CFG" check > /dev/null
    local code=$?
    case $code in
        0) echo "fim check -> exit code ${G}0 (čisté)${N}" ;;
        1) echo "fim check -> exit code ${R}1 (incident)${N}" ;;
        *) echo "fim check -> exit code ${R}$code (chyba)${N}" ;;
    esac
    return "$code"
}
sql() { sqlite3 -readonly -column -header "$DB" "$1"; }
have_sqlite() { command -v sqlite3 > /dev/null; }

# ---------- preconditions ----------
[ "$(id -u)" = 0 ] || { echo "Spustite ako root: sudo $0" >&2; exit 1; }
[ -x "$FIM" ] && [ -f "$CFG" ] || { echo "FIM nie je nasadený: sudo deploy/install.sh" >&2; exit 1; }

# ---------- restore on exit ----------
BACKUP=$(mktemp -d)
ACCEPTED_ABOUT=0
cleanup() {
    rm -f "$SITE"/backdoor.php "$SITE"/hack*.html "$SITE"/about.txt "$SITE"/test
    [ -f "$BACKUP/style.css" ] && cp -a "$BACKUP"/style.css "$BACKUP"/robots.txt "$BACKUP"/index.html "$SITE"/
    if [ "$ACCEPTED_ABOUT" = 1 ]; then
        runuser -u fim -- "$FIM" "$CFG" accept > /dev/null 2>&1
    fi
    rm -rf "$BACKUP"
}
trap cleanup EXIT
trap 'echo; echo "Prerušené, obnovujem web."; exit 130' INT TERM

INTERVAL=$(sed -n 's/.*"interval_seconds": *\([0-9]*\).*/\1/p' "$CFG")
INTERVAL=${INTERVAL:-10}
cp -a "$SITE/style.css" "$SITE/robots.txt" "$SITE/index.html" "$BACKUP/"

clear 2> /dev/null || true
printf '%sFIM – monitorovanie integrity statického webu%s\n' "$B" "$N"
printf 'Autori: %s\n' 'Yaroslav Yakushevych, Daniil Zhylenko'
printf '%s, server %s, kontrola každých %ss\n' "$(date '+%d. %m. %Y %H:%M:%S %Z')" "$(hostname)" "$INTERVAL"

# =====================================================================
step "Projekt" \
    "Rust, jeden program fim s príkazmi init/check/watch/page/accept/alert-test." \
    "Každý modul má jednu úlohu: scan = hash, db = SQLite, alert = Telegram, daily = denný blok."
pause
run "git -c safe.directory='*' -C '$REPO' log --oneline -5"
run "wc -l '$REPO'/src/*.rs | sed 's|$REPO/||'"
run "$FIM 2>&1 | sed -n '3,9p'"
pause

if [ "$TESTS" = 1 ] && [ -n "${SUDO_USER:-}" ] &&
    runuser -u "$SUDO_USER" -- bash -lc 'command -v cargo' > /dev/null 2>&1; then
    step "Automatické testy" \
        "Testy používajú dočasný adresár a falošný Telegram, takže nič neposielajú."
    printf '%s$ cargo test%s\n' "$Y" "$N"
    runuser -u "$SUDO_USER" -- bash -lc 'cd "$1" && cargo test --quiet 2>&1' _ "$REPO" |
        grep -E '^test |test result' | sed -e "s/ ok$/ ${G}ok${N}/" -e "s/FAILED/${R}FAILED${N}/"
    pause
fi

# =====================================================================
step "Nasadenie a práva" \
    "Web patrí rootovi. Monitor beží ako používateľ fim a web môže iba čítať." \
    "Token je v /etc/fim/config.json (root:fim 0640), nie v gite ani v logu."
pause
run "systemctl is-active nginx fim.service fim-page.timer | paste -sd' '"
run "stat -c '%A %U:%G  %n' $SITE $SITE/* /usr/local/bin/fim $CFG /var/lib/fim $DB /var/log/fim $LOG"
run "id fim"
echo "${D}# monitor nemôže meniť web:${N}"
run "runuser -u fim -- touch $SITE/test 2>&1"
run "grep -E '^(User|ExecStart|ProtectSystem|ReadWritePaths|After)=' /etc/systemd/system/fim.service"
run "systemctl list-timers fim-page.timer --no-pager | head -2"
pause

# =====================================================================
step "Baseline v SQLite" \
    "Pre každý súbor: SHA-256, veľkosť, mtime, práva a vlastník." \
    "index.html: hash stránky s denným blokom nahradeným {{DAILY}}, veľkosť a mtime sa menia každý deň."
pause
if have_sqlite; then
    run "sql \"SELECT path, substr(sha256,1,16)||'…' AS sha256, size, printf('%o', mode) AS mode, uid||':'||gid AS owner FROM baseline\""
    echo "${D}# hash v databáze = skutočný SHA-256 súboru:${N}"
    run "sha256sum $SITE/style.css | cut -c1-16"
else
    echo "(sqlite3 nie je nainštalovaný: apt install sqlite3)"
fi
pause

# =====================================================================
step "Čistý stav" "Stránka cez nginx, denný blok s dnešným dátumom a menami."
run "curl -s http://localhost/ | grep 'FIM:daily'"
check || { echo "Web nezodpovedá baseline, opravte ho pred ukážkou."; exit 1; }
pause

# =====================================================================
step "Útok 1: zmena obsahu (style.css)" "Iný SHA-256 → MODIFIED."
pause
mark
run "echo 'body { background: red }' >> $SITE/style.css"
wait_for 'INCIDENT MODIFIED style.css'
show_new
pause

step "Útok 2: zmena práv a vlastníka (robots.txt)" \
    "Obsah rovnaký, ale chmod/chown → METADATA. Súbor vlastnený www-data by mohol prepísať web server."
pause
mark
run "chmod 666 $SITE/robots.txt && chown www-data $SITE/robots.txt"
wait_for 'INCIDENT METADATA robots.txt'
show_new
pause

step "Útok 3: nový súbor (backdoor.php)" "Súbor, ktorý nie je v baseline → ADDED."
pause
mark
run "echo '<?php system(\$_GET[\"c\"]); ?>' > $SITE/backdoor.php"
wait_for 'INCIDENT ADDED backdoor.php'
show_new
pause

step "Útok 4: sfalšovaný denný blok (index.html)" \
    "Blok sa prijme len vtedy, ak sa presne zhoduje s dnešným dátumom a menami z kalendára."
pause
mark
run "sed -i -E 's/(Meniny má [^.]*|nemá meniny nikto)\./Meniny má Hacker./' $SITE/index.html"
run "curl -s http://localhost/ | grep 'FIM:daily'"
wait_for 'INCIDENT DAILY_BLOCK index.html'
show_new
check
if have_sqlite; then
    echo "${D}# otvorené incidenty: rovnaký incident sa v ďalších cykloch neopakuje${N}"
    run "sql 'SELECT kind, path, since FROM incidents'"
fi
pause

# =====================================================================
step "Obnova" "Pôvodné súbory späť → jedna správa RECOVERED na každý incident."
pause
mark
run "rm $SITE/backdoor.php && cp -a $BACKUP/style.css $BACKUP/robots.txt $BACKUP/index.html $SITE/"
wait_for 'RECOVERED' 4
show_new
check
pause

# =====================================================================
step "Lavína: 12 nových súborov naraz" \
    "Viac ako 5 udalostí v jednom cykle → jedna súhrnná správa namiesto 12, detaily v logu."
pause
mark
run "for i in \$(seq -w 1 12); do echo x > $SITE/hack\$i.html; done"
wait_for 'INCIDENT ADDED hack' 12
show_new
mark
run "rm $SITE/hack*.html"
wait_for 'RECOVERED ADDED hack' 12
show_new
pause

# =====================================================================
step "Plánovaná zmena: accept" \
    "Administrátor zmenu potvrdí; každá prijatá zmena je v logu a príde správa." \
    "init baseline nikdy neprepíše, aby útočník nemohol 'legalizovať' zmenený web."
pause
mark
run "printf 'O nás\n' > $SITE/about.txt && chmod 644 $SITE/about.txt"
run "runuser -u fim -- $FIM $CFG accept > /dev/null" && ACCEPTED_ABOUT=1
show_new
check
mark
echo "${D}# vrátenie späť:${N}"
run "rm $SITE/about.txt && runuser -u fim -- $FIM $CFG accept > /dev/null" && ACCEPTED_ABOUT=0
show_new
pause

# =====================================================================
step "Polnoc: aktualizácia denného bloku" \
    "fim-page.timer o 00:00 spustí 'fim page' (root). Nový blok zodpovedá novému dňu → žiadny incident." \
    "Teraz spúšťam službu ručne."
pause
mark
run "systemctl start fim-page.service"
run "curl -s http://localhost/ | grep 'FIM:daily'"
printf '%s  (čakám jeden cyklus monitora, %ss)%s\n' "$D" "$((INTERVAL + 3))" "$N"
sleep $((INTERVAL + 3))
show_new
if new_lines | grep -q INCIDENT; then echo "${R}neočakávaný incident${N}"; else echo "${G}žiadny INCIDENT${N}"; fi
check
pause

# =====================================================================
step "Telegram a token" \
    "Ak Telegram nie je dostupný, správa čaká v tabuľke outbox a pošle sa v ďalšom cykle." \
    "Token sa nikdy nezapíše do logu ani do journalu."
pause
mark
run "runuser -u fim -- $FIM $CFG alert-test > /dev/null; echo exit \$?"
show_new
TOKEN=$(sed -n 's/.*"telegram_bot_token": *"\([^"]*\)".*/\1/p' "$CFG")
if [ -n "$TOKEN" ]; then
    printf '%s$ grep -c <token> %s; journalctl -u fim | grep -c <token>%s\n' "$Y" "$LOG" "$N"
    echo "výskyty tokenu v logu: $(grep -cF "$TOKEN" "$LOG"), v journale: $(journalctl -u fim -u fim-page --no-pager 2> /dev/null | grep -cF "$TOKEN")"
fi
unset TOKEN
pause

# =====================================================================
step "Záver"
if have_sqlite; then
    run "sql \"SELECT (SELECT COUNT(*) FROM baseline) AS baseline, (SELECT COUNT(*) FROM incidents) AS incidents, (SELECT COUNT(*) FROM outbox) AS outbox\""
fi
run "awk '{print \$2}' $LOG | sort | uniq -c | sort -rn"
check
echo
echo "${B}Hotovo. Web je v pôvodnom stave.${N}"
