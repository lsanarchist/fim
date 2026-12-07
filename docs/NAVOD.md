# Návod na inštaláciu a obsluhu FIM

Autori: Yaroslav Yakushevych, Daniil Zhylenko

Postup od čistého servera po bežiace monitorovanie. Overené na Kali Linux 2025.4
vo VirtualBoxe (Rust 1.98, nginx, systemd).

## 1. Čo treba

- Linux so systemd (Debian 12 a novší, Kali), používateľ so `sudo`, prístup na internet.
- Účet v Telegrame (sem prídu upozornenia).
- Balíky:

```sh
sudo apt update
sudo apt install -y cargo gcc libc6-dev nginx curl sqlite3
cargo --version          # treba 1.85 alebo novší
```

`sqlite3` a `curl` program nepotrebuje, slúžia na kontrolu a na demo.

## 2. Telegram bot a chat_id

1. V Telegrame napíšte **@BotFather**, príkaz `/newbot`, zadajte meno a
   používateľské meno končiace na `bot`. Dostanete token v tvare `123456789:AA…`.
2. Otvorte svojho bota a stlačte **Start** (bez toho vám bot nemôže písať).
3. Zistite chat_id (token sa nezobrazí ani neuloží do histórie):

```sh
read -rs TOKEN          # vložte token a stlačte Enter
curl -s "https://api.telegram.org/bot$TOKEN/getUpdates" | grep -o '"chat":{"id":-\?[0-9]*'
```

Číslo za `"id":` je chat_id. Pre skupinu pridajte bota do skupiny, napíšte tam
`/start@meno_bota`; chat_id skupiny je záporné.

## 3. Zostavenie a testy

```sh
cd fim
cargo build --release
cargo test               # očakávaný výsledok: 15 passed
```

## 4. Inštalácia na server

```sh
sudo deploy/install.sh                  # 1. beh: vytvorí /etc/fim/config.json a skončí
sudo nano /etc/fim/config.json          # doplniť telegram_bot_token a telegram_chat_id
sudo deploy/install.sh                  # 2. beh: stránka, baseline, nginx, systemd
```

Druhý beh vytvorí používateľa `fim`, skopíruje program do `/usr/local/bin`,
web do `/var/www/fim` (len pri prvej inštalácii), zapíše dnešnú stránku,
vytvorí baseline, nastaví nginx, logrotate a zapne `fim.service` a `fim-page.timer`.
Opakované spustenie existujúci web ani baseline nemení.

Kontrola po inštalácii:

```sh
systemctl is-active nginx fim fim-page.timer            # 3× active
curl -s http://localhost/ | grep FIM:daily              # dnešný dátum a meniny
sudo -u fim fim /etc/fim/config.json alert-test         # správa príde do Telegramu, exit 0
sudo -u fim fim /etc/fim/config.json check; echo $?     # 0 = web je v poriadku
tail /var/log/fim/fim.log
```

## 5. Bežná obsluha

V príkazoch nižšie `CFG=/etc/fim/config.json`.

| Úloha | Príkaz |
|---|---|
| stav monitora | `systemctl status fim` |
| sledovať log | `tail -f /var/log/fim/fim.log` (alebo `journalctl -u fim -f`) |
| jedna kontrola | `sudo -u fim fim $CFG check` – exit 0 čisté, 1 incident, 2 chyba |
| otvorené incidenty | `sudo sqlite3 /var/lib/fim/baseline.db 'select * from incidents'` |
| neodoslané správy | `sudo sqlite3 /var/lib/fim/baseline.db 'select id, last_error from outbox'` |
| ďalšie spustenie časovača | `systemctl list-timers fim-page.timer` |
| denný blok hneď | `sudo systemctl start fim-page.service` |
| nový token alebo chat_id | upraviť `$CFG`, `sudo systemctl restart fim`, `alert-test` |

**Plánovaná zmena webu** (napr. nový `style.css`): zmeniť súbor a potvrdiť ho.

```sh
sudo cp style.css /var/www/fim/style.css
sudo -u fim fim $CFG accept
```

Monitor medzitým nahlási incident, to je v poriadku. `accept` zapíše každú prijatú
zmenu do logu (`ACCEPTED …`), zatvorí incidenty a pošle správu „baseline zmenená
administrátorom“. Ak sa nič nezmenilo, odmietne.

**Zmena šablóny `index.html`** – baseline sa vytvorí znova:

```sh
sudo systemctl stop fim
sudo mv /var/lib/fim/baseline.db /var/lib/fim/baseline.db.old
sudo install -m 0644 index.template.html /usr/local/share/fim/
sudo fim $CFG page
sudo -u fim fim $CFG init
sudo systemctl start fim
```

**Incident**: v logu je riadok `INCIDENT <TYP> <súbor> <detail>`. Súbor
preskúmajte; `page` upravenú stránku zámerne neopraví (dôkazy ostanú). Po obnove
pôvodného súboru (aj s právami a časom, napr. zo zálohy cez `cp -a`) príde
správa „obnovené“. Ak ide o želanú zmenu, použite `accept`.

## 6. Demo

```sh
sudo scripts/demo.sh 2>&1 | tee docs/demo-output.txt
```

Trvá asi 2 minúty. Web musí byť na začiatku čistý. Skript zmení `style.css`,
pridá `backdoor.php`, zmaže `robots.txt`, sfalšuje denný blok, potom všetko vráti
a spustí denný časovač. V termináli zastaví na každom riadku `>>> SCREENSHOT`.

## 7. Vyskúšanie bez inštalácie

Bez `sudo` a bez systemd, priamo v repozitári:

```sh
cp config.example.json config.json
# v config.json nastaviť relatívne cesty:
#   "site_dir": "site", "database": "baseline.db", "log_file": "fim.log",
#   "template": "index.template.html", "namedays": "namedays.json"
# a token + chat_id (alebo vymyslený token v správnom tvare, potom správy neprídu)
F=target/release/fim
$F config.json page       # vytvorí site/index.html
$F config.json init       # baseline.db
$F config.json check      # exit 0
echo "a{}" >> site/style.css
$F config.json check      # INCIDENT MODIFIED style.css, exit 1
$F config.json accept     # prijatie zmeny, potom check vráti 0
$F config.json watch      # kontrola každých 10 s, Ctrl+C ukončí
```

`config.json`, `site/index.html`, `*.db` a `*.log` sú v `.gitignore`.

## 8. Riešenie problémov

| Hlásenie | Príčina a riešenie |
|---|---|
| `baseline is empty; run init first` | baseline ešte neexistuje – `page`, potom `init` |
| `index.html does not match the template; run page first` | stránka nie je dnešná verzia šablóny – spustiť `page` |
| `baseline already exists; use accept to confirm changes` | `init` nikdy neprepíše baseline – na zmenu `accept` |
| `cannot create a baseline from a damaged site: …` | niektorý súbor sa nedá čítať alebo je zlý denný blok – opraviť práva/obsah |
| `the site already matches the baseline` | `accept` nemá čo prijať |
| `baseline has an old format; delete the database and run init again` | databáza zo staršej verzie (bez uid/gid) – postup ako pri zmene šablóny |
| `invalid config.json` … `unknown field` | preklep v názve poľa; povolené polia sú v README |
| `telegram_bot_token has an invalid format` | token nemá tvar `číslice:aspoň 20 znakov` |
| `ALERT_FAILED … HTTP 401: Unauthorized` | zlý token |
| `ALERT_FAILED … HTTP 400: Bad Request: chat not found` | zlé chat_id, alebo ste botovi ešte nenapísali Start |
| `ALERT_FAILED … Telegram unreachable` | server nemá sieť; správy čakajú v `outbox` a odošlú sa neskôr |
| `PAGE_REFUSED index.html differs from the baseline outside the daily block` | stránka bola zmenená – je to incident, preskúmať a obnoviť zo zálohy |

## 9. Odinštalovanie

Opačný postup k `deploy/install.sh`:

```sh
sudo systemctl disable --now fim.service fim-page.timer
sudo rm /etc/systemd/system/fim.service /etc/systemd/system/fim-page.service /etc/systemd/system/fim-page.timer
sudo systemctl daemon-reload
sudo rm /etc/nginx/sites-enabled/fim /etc/nginx/sites-available/fim /etc/logrotate.d/fim
sudo rm -r /etc/fim /var/lib/fim /var/log/fim /usr/local/share/fim /usr/local/bin/fim
sudo userdel fim
sudo systemctl reload nginx
```

Web `/var/www/fim` ostane; zmažte ho ručne, ak ho už nepotrebujete.
