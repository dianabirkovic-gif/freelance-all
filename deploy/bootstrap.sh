#!/usr/bin/env bash
# Freelance OS: set up (or update) the whole site on a fresh Ubuntu 24.04 server with one command.
#
#   curl -fsSL https://raw.githubusercontent.com/dianabirkovic-gif/freelance-all/claude/launch-week-1/deploy/bootstrap.sh -o bootstrap.sh
#   sudo bash bootstrap.sh freelanceos.com.ua
#
# What it does, in order (safe to run again; nothing is deleted):
#   swap on small servers, system updates, firewall (SSH, 80, 443 only), Docker, the three repos at
#   $BRANCH under /opt/freelanceos, deploy/.env with generated secrets (asks for the owner's email and,
#   optionally, the Telegram bot), a DNS check, build + start, nightly backups, an update command.
# Secrets are typed into the server only. They never go into the repos or into chat.
set -euo pipefail

# Step 5 rewrites the repo's copy of this file, and bash reads a script as it runs: run from a
# private copy so an update can't change the lines under our feet.
if [ "${FOS_SELFCOPY:-0}" != 1 ]; then
  cp "$0" /tmp/freelanceos-bootstrap.sh
  FOS_SELFCOPY=1 exec bash /tmp/freelanceos-bootstrap.sh "$@"
fi

DOMAIN="${1:-}"
BRANCH="${BRANCH:-claude/launch-week-1}"
OWNER_REPO="${OWNER_REPO:-dianabirkovic-gif}"
APP_DIR="${APP_DIR:-/opt/freelanceos}"
DEPLOY_DIR="$APP_DIR/freelance-all/deploy"
DC=(docker compose -f docker-compose.prod.yml --env-file .env)

say()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\n\033[1;33m!!  %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31mXX  %s\033[0m\n' "$*" >&2; exit 1; }

[ -n "$DOMAIN" ] || die "Вкажи домен: sudo bash bootstrap.sh freelanceos.com.ua"
case "$DOMAIN" in http*|*/*|*" "*) die "Домен без https:// і без слешів, наприклад freelanceos.com.ua" ;; esac
[ "$(id -u)" = 0 ] || die "Запусти через sudo або від root."
. /etc/os-release
[ "${ID:-}" = ubuntu ] || warn "Скрипт перевірено для Ubuntu 24.04, а тут ${PRETTY_NAME:-невідома система}."

# --- 1. Swap: the first build (Maven + npm) does not fit in 2 GB of RAM without it. ---
MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
if [ "$MEM_MB" -lt 6000 ] && [ -z "$(swapon --show=NAME --noheadings)" ]; then
  say "Додаю 4 ГБ swap (пам'яті ${MEM_MB} МБ)"
  [ -e /swapfile ] || fallocate -l 4G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# --- 2. System packages and automatic security updates. ---
say "Оновлюю систему (кілька хвилин)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get -yq -o Dpkg::Options::=--force-confold upgrade
apt-get -yq install git curl openssl ufw unattended-upgrades dnsutils ca-certificates

# --- 3. Firewall: only SSH, HTTP and HTTPS. Docker publishes only Caddy's 80/443. ---
say "Налаштовую фаєрвол"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow OpenSSH >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw allow 443/udp >/dev/null
ufw --force enable >/dev/null

# --- 4. Docker. ---
if ! command -v docker >/dev/null 2>&1; then
  say "Встановлюю Docker"
  curl -fsSL https://get.docker.com | sh
fi
docker compose version >/dev/null || die "Немає docker compose після встановлення Docker."

# Something else (an old nginx or Apache) holding 80/443 would stop the site from starting.
BUSY=$(ss -ltnp '( sport = :80 or sport = :443 )' | grep -v -E 'docker-proxy|State' || true)
if [ -n "$BUSY" ]; then
  ss -ltnp '( sport = :80 or sport = :443 )'
  die "Порти 80 або 443 уже зайняті іншою програмою (вище видно, якою). Її треба зупинити, а потім запустити скрипт ще раз."
fi

# --- 5. Code: the three public repos at $BRANCH, side by side. ---
say "Завантажую код (гілка $BRANCH)"
mkdir -p "$APP_DIR"
for repo in freelance-all frilance-backend frilance-frontend; do
  dir="$APP_DIR/$repo"
  if [ -d "$dir/.git" ]; then
    git -C "$dir" fetch -q origin "$BRANCH"
    git -C "$dir" checkout -q --force --detach FETCH_HEAD
  else
    git clone -q --branch "$BRANCH" "https://github.com/$OWNER_REPO/$repo.git" "$dir"
  fi
  echo "  $repo: $(git -C "$dir" rev-parse --short HEAD)"
done

# A copy of this script downloaded earlier may be older than the one just fetched: run the new one.
if [ "${FOS_REEXEC:-0}" != 1 ] && ! cmp -s "$0" "$DEPLOY_DIR/bootstrap.sh"; then
  say "Запускаю новішу версію цього скрипта"
  FOS_REEXEC=1 FOS_SELFCOPY=0 BRANCH="$BRANCH" OWNER_REPO="$OWNER_REPO" APP_DIR="$APP_DIR" \
    exec bash "$DEPLOY_DIR/bootstrap.sh" "$DOMAIN"
fi

# --- 6. deploy/.env: secrets generated here, the rest asked once. ---
cd "$DEPLOY_DIR"
[ -f .env ] || cp .env.example .env
chmod 600 .env

getv() { sed -n "s/^$1=//p" .env | tail -n 1; }
setv() { # key value: replace the line, or add it
  local tmp; tmp=$(mktemp)
  awk -v k="$1" -v v="$2" 'index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next } { print }
    END { if (!done) print k "=" v }' .env > "$tmp"
  cat "$tmp" > .env && rm -f "$tmp"
}
ask() { # prompt [silent]
  local answer
  if [ "${2:-}" = silent ]; then read -r -s -p "$1" answer < /dev/tty; echo > /dev/tty
  else read -r -p "$1" answer < /dev/tty; fi
  printf '%s' "$answer" | tr -d '[:space:]'
}

say "Налаштування сайту (.env)"
# Moving to a new domain (freelanceos.com.ua -> vedy.com.ua): the old address, and its www, keep
# working as permanent redirects to the new one, so links people already have still open.
OLD_SITE=$(getv SITE_ADDRESS)
if [ -n "$OLD_SITE" ] && [ "$OLD_SITE" != "$DOMAIN" ]; then
  # Check the new domain already leads here before touching .env, so a too-early run changes nothing.
  move_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") print $(i + 1)}')
  move_dns=$(dig +short A "$DOMAIN" @1.1.1.1 | tail -n 1)
  if [ "${SKIP_DNS_CHECK:-0}" != 1 ] && [ "$move_ip" != "$move_dns" ]; then
    die "Сайт поки лишається на $OLD_SITE: $DOMAIN ще не веде на цей сервер ($move_ip).
    У панелі домену $DOMAIN зроби A-запис: ім'я @, значення $move_ip.
    Через 15-30 хвилин запусти цю саму команду ще раз."
  fi
  old_list=$(getv OLD_ADDRESSES)
  for a in "$OLD_SITE" "$(getv WWW_ADDRESS)"; do
    [ -n "$a" ] || continue
    [ "$a" != "$DOMAIN" ] && [ "$a" != "www.$DOMAIN" ] || continue
    case ", $old_list, " in *", $a, "*) ;; *) old_list="${old_list:+$old_list, }$a" ;; esac
  done
  setv OLD_ADDRESSES "$old_list"
  setv WWW_ADDRESS ""
  echo "  Нова адреса: $DOMAIN. Старі ($old_list) вестимуть на неї."
fi
# A domain that was moved away from and back again is no longer an "old" one.
if [ -n "$(getv OLD_ADDRESSES)" ]; then
  kept=""
  IFS=',' read -r -a parts <<< "$(getv OLD_ADDRESSES)"
  for a in "${parts[@]}"; do
    a=$(printf '%s' "$a" | tr -d '[:space:]')
    [ -n "$a" ] && [ "$a" != "$DOMAIN" ] && [ "$a" != "www.$DOMAIN" ] && kept="${kept:+$kept, }$a"
  done
  setv OLD_ADDRESSES "$kept"
fi
setv SITE_ADDRESS "$DOMAIN"
setv CORS_ALLOWED_ORIGINS "https://$DOMAIN"
setv APP_PUBLIC_URL "https://$DOMAIN"
[ -n "$(getv DB_PASSWORD)" ] || setv DB_PASSWORD "$(openssl rand -hex 24)"
[ -n "$(getv JWT_SECRET)" ] || setv JWT_SECRET "$(openssl rand -base64 48 | tr -d '\n')"
[ -n "$(getv TELEGRAM_WEBHOOK_SECRET)" ] || setv TELEGRAM_WEBHOOK_SECRET "$(openssl rand -hex 32)"
# A 2 GB server shares its memory with Postgres and Caddy: keep Java's share smaller there.
# Only the two values set here are changed again, so a server that grew from 2 to 4 GB gets the larger
# share on the next update; a value set by hand stays.
java_opts=$(getv JAVA_TOOL_OPTIONS)
if [ -z "$java_opts" ] || [ "$java_opts" = "-XX:MaxRAMPercentage=40" ] || [ "$java_opts" = "-XX:MaxRAMPercentage=60" ]; then
  if [ "$MEM_MB" -lt 3500 ]; then setv JAVA_TOOL_OPTIONS "-XX:MaxRAMPercentage=40"
  else setv JAVA_TOOL_OPTIONS "-XX:MaxRAMPercentage=60"; fi
fi

if [ -z "$(getv BILLING_FREE_ACCOUNT_EMAILS)" ]; then
  email=$(ask "Email власника сайту (безкоштовний доступ і відгуки на пошту): ")
  if [ -n "$email" ]; then
    setv BILLING_FREE_ACCOUNT_EMAILS "$email"
    [ -n "$(getv FEEDBACK_NOTIFY_EMAILS)" ] || setv FEEDBACK_NOTIFY_EMAILS "$email"
  fi
fi

ask_text() { # prompt: keeps the spaces inside (a name, an address), trims the ends
  local answer
  read -r -p "$1" answer < /dev/tty
  answer="${answer#"${answer%%[![:space:]]*}"}"; answer="${answer%"${answer##*[![:space:]]}"}"
  printf '%s' "$answer"
}

# The owner's details for /terms and /privacy (the law wants them there; the code on GitHub is public,
# so they live only in this .env): `sudo FOS_OWNER=1 freelanceos-update` asks for them again.
if [ "${FOS_OWNER:-0}" = 1 ]; then
  echo "Дані власника для умов користування (як у виписці з ЄДР)."
  owner_name=$(ask_text "ПІБ ФОП, наприклад Іваненко Іванна Іванівна: ")
  owner_tax=$(ask "РНОКПП (10 цифр): ")
  case "$owner_tax" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) die "РНОКПП має бути з 10 цифр. Нічого не змінила." ;;
  esac
  owner_address=$(ask_text "Адреса ФОП, як у виписці, наприклад Закарпатська обл., м. Ужгород, вул. ..., буд. ...: ")
  [ -n "$owner_name" ] && [ -n "$owner_address" ] || die "ПІБ і адреса не можуть бути порожніми. Нічого не змінила."
  case "$owner_name$owner_address" in
    *'\'*|*'$'*|*'"'*) die "Без символів \\, \$ і лапок, будь ласка. Нічого не змінила." ;;
  esac
  setv LEGAL_OWNER_NAME "$owner_name"
  setv LEGAL_OWNER_TAX_ID "$owner_tax"
  setv LEGAL_OWNER_ADDRESS "$owner_address"
  echo "  Записала. Вони з'являться на сторінках умов після перезапуску."
fi

# Meta stats for the owner's own clients: `sudo FOS_META=1 freelanceos-update` asks for the system user's
# token from Business Manager (hidden). Read-only permissions; an empty answer turns Meta off again.
if [ "${FOS_META:-0}" = 1 ]; then
  echo "Ключ Meta (маркер системного користувача з Business Manager)."
  meta_token=$(ask "Встав ключ (символи не видно, це нормально), або Enter, щоб вимкнути Meta: " silent)
  case "$meta_token" in
    ''|*[!A-Za-z0-9_-]*) [ -z "$meta_token" ] || die "Це не схоже на ключ Meta (лише літери й цифри). Нічого не змінила." ;;
  esac
  setv META_ACCESS_TOKEN "$meta_token"
  if [ -n "$meta_token" ]; then echo "  Ключ Meta записано."; else echo "  Meta вимкнено."; fi
fi

# A new bot, not a rename: `sudo FOS_NEW_BOT=1 freelanceos-update` asks for its token again (hidden).
# The old bot's id goes to TELEGRAM_PREVIOUS_BOT_ID, so the backend clears the chats saved for it and
# people reconnect with «Підключити Telegram». A new webhook secret shuts the old bot out.
if [ "${FOS_NEW_BOT:-0}" = 1 ]; then
  echo "Новий бот Telegram."
  token=$(ask "Токен нового бота від @BotFather (символи не видно, це нормально): " silent)
  case "$token" in
    [0-9]*:*) ;;
    *) die "Це не схоже на токен бота (цифри, двокрапка, далі літери). Нічого не змінила." ;;
  esac
  name=$(ask "Ім'я нового бота без @, наприклад vedy_ua_bot: ")
  [ -n "$name" ] || die "Ім'я бота порожнє. Нічого не змінила."
  old=$(getv TELEGRAM_BOT_TOKEN)
  if [ -n "$old" ] && [ "${old%%:*}" != "${token%%:*}" ]; then setv TELEGRAM_PREVIOUS_BOT_ID "${old%%:*}"; fi
  setv TELEGRAM_BOT_TOKEN "$token"
  setv TELEGRAM_BOT_USERNAME "${name#@}"
  setv TELEGRAM_WEBHOOK_SECRET "$(openssl rand -hex 32)"
  echo "  Бот змінено на @${name#@}."
fi

if [ -z "$(getv TELEGRAM_BOT_TOKEN)" ]; then
  echo "Бот Telegram (сповіщення й відгуки). Немає бота — натисни Enter, додаси пізніше, запустивши скрипт ще раз."
  token=$(ask "Токен бота від @BotFather (символи не видно, це нормально): " silent)
  if [ -n "$token" ]; then
    name=$(ask "Ім'я бота без @, наприклад vedy_bot: ")
    setv TELEGRAM_BOT_TOKEN "$token"
    setv TELEGRAM_BOT_USERNAME "${name#@}"
  fi
fi

if [ -z "$(getv SPRING_MAIL_HOST)" ]; then
  echo "Пошта Brevo (листи «Забули пароль?» і відгуки на email). Ще не налаштована в Brevo — натисни Enter, додаси пізніше, запустивши оновлення ще раз."
  mail_login=$(ask "Логін SMTP з Brevo (сторінка SMTP & API, вкладка SMTP), наприклад 9a1b2c001@smtp-brevo.com: ")
  if [ -n "$mail_login" ]; then
    mail_key=$(ask "Ключ SMTP з Brevo (символи не видно, це нормально): " silent)
    mail_from=$(ask "Адреса відправника, Enter = noreply@$DOMAIN: ")
    [ -n "$mail_from" ] || mail_from="noreply@$DOMAIN"
    if [ -n "$mail_key" ]; then
      setv SPRING_MAIL_HOST "smtp-relay.brevo.com"
      setv SPRING_MAIL_PORT "587"
      setv SPRING_MAIL_USERNAME "$mail_login"
      setv SPRING_MAIL_PASSWORD "$mail_key"
      setv MAIL_FROM "Vedy <$mail_from>"
      echo "  OK: пошта підключена, листи йтимуть від $mail_from"
    else
      warn "Ключ порожній, пошту не підключено. Запусти оновлення ще раз, коли матимеш ключ."
    fi
  fi
fi

# --- 7. DNS must already point here, or Let's Encrypt refuses (and rate-limits) the certificate. ---
say "Перевіряю, що $DOMAIN веде на цей сервер"
SERVER_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") print $(i + 1)}')
DNS_IP=$(dig +short A "$DOMAIN" @1.1.1.1 | tail -n 1)
if [ "${SKIP_DNS_CHECK:-0}" != 1 ] && [ "$SERVER_IP" != "$DNS_IP" ]; then
  die "Домен $DOMAIN зараз веде на '${DNS_IP:-нікуди}', а IP цього сервера $SERVER_IP.
    У панелі домену зроби A-запис: ім'я @ (сам домен), значення $SERVER_IP, і прибери інші A-записи для @.
    Через 5-30 хвилин запусти цей самий скрипт ще раз: усе вже зроблене він пропустить."
fi
echo "  OK: $DOMAIN -> $SERVER_IP"
if [ "$(dig +short A "www.$DOMAIN" @1.1.1.1 | tail -n 1)" = "$SERVER_IP" ]; then
  setv WWW_ADDRESS "www.$DOMAIN"
  echo "  OK: www.$DOMAIN -> $SERVER_IP (переадресація на $DOMAIN)"
fi

# --- 8. Database first (so every question comes before the long build), then build and start. ---
"${DC[@]}" config >/dev/null
# A database left on this server from an earlier setup keeps its old password, and the backend
# then can't log in. Postgres trusts connections from inside its own container, so set the
# password to the one in .env every time (a no-op on a fresh database).
"${DC[@]}" up -d postgres
for _ in $(seq 1 30); do
  [ "$("${DC[@]}" ps postgres --format '{{.Health}}' 2>/dev/null)" = healthy ] && break
  sleep 2
done
# shellcheck disable=SC2016  # expanded inside the container, where the variables live
"${DC[@]}" exec -T postgres sh -c \
  'echo "ALTER USER :\"usr\" PASSWORD :'"'"'pw'"'"';" | psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres -v pw="$POSTGRES_PASSWORD" -v usr="$POSTGRES_USER"' \
  || warn "Не вдалося звірити пароль бази; якщо сайт не відповідає, надішли журнал backend."

# A database from an early test can hold the owner's account as somebody else's team member.
# claim-agency.sh asks, then makes it the owner of its own agency; it does nothing otherwise.
OWNER_EMAIL=$(getv BILLING_FREE_ACCOUNT_EMAILS | cut -d, -f1 | tr -d '[:space:]')
if [ -n "$OWNER_EMAIL" ]; then
  bash "$DEPLOY_DIR/claim-agency.sh" "$OWNER_EMAIL" || warn "Не вдалося змінити власника агенції; надішли фото цього екрана."
fi

# Build one image at a time: two builds at once don't fit in a small server.
say "Збираю сайт (перший раз 10-20 хвилин на малому сервері)"
"${DC[@]}" build backend
"${DC[@]}" build web
"${DC[@]}" up -d
docker image prune -f >/dev/null   # old images from earlier builds; the disk is small

say "Чекаю, поки все запуститься"
for _ in $(seq 1 60); do
  state=$("${DC[@]}" ps backend --format '{{.Health}}' 2>/dev/null || true)
  [ "$state" = healthy ] && break
  sleep 5
done
[ "${state:-}" = healthy ] || { "${DC[@]}" logs --tail=60 backend; die "Сервер сайту не запустився, причина в журналі вище."; }
for _ in $(seq 1 24); do
  curl -fsS --max-time 10 "https://$DOMAIN/actuator/health" >/dev/null 2>&1 && break
  sleep 5
done
curl -fsS --max-time 10 "https://$DOMAIN/actuator/health" >/dev/null 2>&1 \
  || { "${DC[@]}" logs --tail=40 web; die "HTTPS ще не працює, причина в журналі вище (найчастіше DNS)."; }

# --- 9. Nightly backups: database + uploaded files, kept 14 days on this server. ---
install -d -m 700 /var/backups/freelanceos
cat > /usr/local/bin/freelanceos-backup <<EOF
#!/usr/bin/env bash
set -euo pipefail
cd "$DEPLOY_DIR"
STAMP=\$(date +%F-%H%M)
docker compose -f docker-compose.prod.yml --env-file .env exec -T postgres \\
  sh -c 'pg_dump -U "\$POSTGRES_USER" -Fc "\$POSTGRES_DB"' > /var/backups/freelanceos/db-\$STAMP.dump
test -s /var/backups/freelanceos/db-\$STAMP.dump
docker compose -f docker-compose.prod.yml --env-file .env exec -T backend \\
  tar -czf - -C /data/uploads . > /var/backups/freelanceos/uploads-\$STAMP.tar.gz
find /var/backups/freelanceos -type f -mtime +14 -delete
EOF
chmod 700 /usr/local/bin/freelanceos-backup
echo "15 3 * * * root /usr/local/bin/freelanceos-backup >> /var/log/freelanceos-backup.log 2>&1" > /etc/cron.d/freelanceos-backup
/usr/local/bin/freelanceos-backup

# --- 10. One command for later updates: backup, new code, rebuild. ---
cat > /usr/local/bin/freelanceos-update <<EOF
#!/usr/bin/env bash
# Back up, fetch the newest code of the branch and restart the site.
set -euo pipefail
/usr/local/bin/freelanceos-backup
# The copy on this server fetches the newest code and then runs the newest version of itself.
BRANCH="$BRANCH" bash "$DEPLOY_DIR/bootstrap.sh" "$DOMAIN"
EOF
chmod 700 /usr/local/bin/freelanceos-update

say "Готово: https://$DOMAIN"
cat <<EOF
  Стан:        cd $DEPLOY_DIR && docker compose -f docker-compose.prod.yml ps
  Журнал:      cd $DEPLOY_DIR && docker compose -f docker-compose.prod.yml logs --tail=100 backend
  Оновлення:   sudo freelanceos-update
  Копії бази:  /var/backups/freelanceos (щоночі о 03:15, 14 днів)
  Секрети лежать тільки тут: $DEPLOY_DIR/.env. Не пересилай цей файл.
EOF
[ -n "$(getv LEGAL_OWNER_NAME)" ] || warn "Дані власника для умов ще не вписані: на сторінках умов стоїть «уточнюється». Впиши їх: sudo FOS_OWNER=1 freelanceos-update"
[ -n "$(getv SPRING_MAIL_HOST)" ] || warn "Пошта ще не підключена: листи для відновлення пароля й відгуки на email не надсилаються. Telegram працює."
