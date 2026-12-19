#!/usr/bin/env bash
# Make the site owner's account the owner of its own agency, once, with questions only.
#
#   bash claim-agency.sh EMAIL
#
# For a database brought over from an early test, where EMAIL is a team member of someone else's
# agency (so the site hides «Команда» from them). Asks before anything changes, then in one
# transaction: EMAIL becomes the owner of a new, empty agency, and each colleague the owner says
# "y" to moves into it with their login, password and access as they were. Everyone else, and the
# old agency's clients and posts, stay where they are. Does nothing when EMAIL already owns an
# agency, so bootstrap.sh can run it every time.
set -euo pipefail
EMAIL="${1:?usage: bash claim-agency.sh EMAIL}"
cd "$(dirname "$0")"
# How to reach psql: the compose service by default; tests point it at another container.
read -r -a PSQL_EXEC <<< "${PSQL_EXEC:-docker compose -f docker-compose.prod.yml --env-file .env exec -T postgres}"

sql() { # SQL on stdin, EMAIL as :'email', extra psql -v pairs as arguments; prints unaligned rows
  # shellcheck disable=SC2016  # expanded inside the container
  "${PSQL_EXEC[@]}" sh -c 'u="$1"; shift; psql -X -q -At -F "|" -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v email="$u" "$@"' \
    sh "$EMAIL" "$@"
}

ME=$(sql <<'SQL'
SELECT m.id, m.full_name, o.full_name
  FROM user_account m JOIN user_account o ON o.id = m.agency_owner_id
 WHERE lower(m.email) = lower(:'email') AND m.status = 'ACTIVE';
SQL
)
[ -n "$ME" ] || exit 0   # already an owner (or no such account): nothing to do
IFS='|' read -r MY_ID MY_NAME OLD_OWNER <<< "$ME"
exec 3< "${ANSWERS:-/dev/tty}"   # answers come from the keyboard (a file in tests)

echo
echo "Акаунт «$MY_NAME» ($EMAIL) зараз записаний працівником в агенції «$OLD_OWNER»,"
echo "тому на сайті не видно «Команди». Можна зробити його власником нової агенції."
read -r -u 3 -p "Зробити «$MY_NAME» власником нової агенції? [y/N] " answer
case "$answer" in y|Y|yes|так|Так|т|Т) ;; *) echo "Нічого не змінено."; exit 0 ;; esac

MOVE=()
while IFS='|' read -r id name; do
  [ -n "$id" ] || continue
  read -r -u 3 -p "Перенести «$name» у нову агенцію (вхід і пароль лишаються)? [y/N] " answer
  case "$answer" in y|Y|yes|так|Так|т|Т) MOVE+=("$id") ;; esac
done < <(sql <<'SQL'
SELECT u.id, u.full_name
  FROM user_account u
 WHERE u.agency_owner_id = (SELECT agency_owner_id FROM user_account WHERE lower(email) = lower(:'email'))
   AND lower(u.email) <> lower(:'email') AND u.status = 'ACTIVE'
 ORDER BY u.full_name;
SQL
)

IDS="'00000000-0000-0000-0000-000000000000'"
for id in "${MOVE[@]}"; do
  [[ "$id" =~ ^[0-9a-f-]{36}$ ]] || { echo "Unexpected id: $id" >&2; exit 1; }
  IDS="$IDS,'$id'"
done

sql -v me="$MY_ID" -v ids="$IDS" <<'SQL'
BEGIN;
UPDATE user_account SET role = 'OWNER', work_mode = 'AGENCY', agency_owner_id = NULL WHERE id = :'me';
-- The workload card reads team_member: the owner isn't a member of their own team, the moved are.
DELETE FROM team_member WHERE user_id = :'me';
UPDATE user_account SET agency_owner_id = :'me' WHERE id IN (:ids);
UPDATE team_member SET owner_id = :'me' WHERE user_id IN (:ids);
COMMIT;
SQL
echo "Готово: «$MY_NAME» тепер власник агенції, перенесено людей: ${#MOVE[@]}."
echo "На сайті вийди з акаунта й увійди знову."
