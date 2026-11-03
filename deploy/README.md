# Déploiement d'It's a Plan

Production : https://linear.jimmydore.fr (web) et https://linear-api.jimmydore.fr (api),
sur le VPS Hetzner `77.42.23.215` (alias SSH `hetzner`), à côté des autres stacks Docker.

Ce dépôt ne contient pas le code de l'app : il fait tourner les images publiées par
[croffasia/itsaplan](https://github.com/croffasia/itsaplan) (`ghcr.io/croffasia/itsaplan-*`),
à la version fixée dans `docker-compose.yml`.

## Comment ça marche

Chaque push sur `main` lance `.github/workflows/deploy.yml` :

1. **deploy** :
   - vérifie que les cinq secrets de l'app sont présents, sans antislash ni retour à la ligne ;
   - se connecte en SSH à `root@77.42.23.215` avec la clé `DEPLOY_SSH_KEY` ;
   - clone le dépôt public en HTTPS dans `/root/itsaplan` (ou `git fetch` +
     `git checkout -B main origin/main`) ;
   - écrit `/root/itsaplan/.env` (mode 600) par stdin SSH ;
   - `docker compose pull`, `docker compose up -d --remove-orphans`, `docker image prune -f` ;
   - attend que les six conteneurs soient sains, vus depuis le serveur (`itsaplan-migrate`,
     ponctuel, a appliqué les migrations avant leur démarrage) ;
   - si les secrets R2 sont là, écrit `/root/.itsaplan-backup.env` et installe
     `/etc/cron.d/itsaplan-backup` ; sinon, supprime les deux.
2. **health** : attend jusqu'à 150 s que `https://linear.jimmydore.fr/login` et
   `https://linear-api.jimmydore.fr/` répondent 200 en GET et en HEAD. L'app n'a pas de
   route `/health`.

| Conteneur | Rôle | Réseaux |
|---|---|---|
| `itsaplan-web` | Next.js, port 3001 | privé + `ravetycoon_default` |
| `itsaplan-api` | Elysia (Bun), port 3000 | privé + `ravetycoon_default` |
| `itsaplan-migrate` | ponctuel : dump puis migrations, puis s'arrête | privé |
| `itsaplan-worker` | webhooks, notifications, agents | privé |
| `itsaplan-bot` | bot Telegram (une seule instance) | privé |
| `itsaplan-postgres` | Postgres 17 | privé |
| `itsaplan-minio` | RustFS, pièces jointes (S3) | privé |

Aucun port n'est publié sur l'hôte. Le Caddy partagé (dépôt RaveTycoon, `deploy/Caddyfile`)
envoie `linear.jimmydore.fr` vers `itsaplan-web:3001` et `linear-api.jimmydore.fr` vers
`itsaplan-api:3000`. Le cookie de session est posé sur `.jimmydore.fr` (dérivé d'`APP_URL`)
pour que le web lise la session posée par l'api.

Pour redéployer sans nouveau commit : onglet Actions, « Deploy to Hetzner »,
« Run workflow ».

## Mettre à jour l'app

1. Lire les [notes de version](https://github.com/croffasia/itsaplan/releases), section
   « Breaking changes » de chaque version sautée.
2. Remplacer la version des cinq images `itsaplan-*` dans `docker-compose.yml`
   (`itsaplan-migrate` utilise l'image de l'api ; les tags sont sans `v` : `1.9.0`).
3. Pousser. `itsaplan-migrate` fait un `pg_dump` dans le volume `itsaplan_db-backups`, puis
   migre. S'il échoue, `docker compose up` s'arrête là : api, worker et bot ne redémarrent
   pas sur la nouvelle version.

## Secrets GitHub Actions

| Secret | Contenu |
|---|---|
| `DEPLOY_SSH_KEY` | clé privée `~/.ssh/deploy_itsaplan` (commentaire `github-actions-itsaplan`) |
| `DEPLOY_KNOWN_HOSTS` | `ssh-keyscan 77.42.23.215` |
| `POSTGRES_PASSWORD`, `BETTER_AUTH_SECRET`, `APP_ENCRYPTION_KEY`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY` | générés, copiés du trousseau macOS |
| `R2_ENDPOINT`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `SLACK_WEBHOOK_URL` | sauvegardes, repris des autres projets |

Lire un secret généré : `security find-generic-password -s itsaplan-<secret-en-kebab> -w`
(par ex. `itsaplan-postgres-password`). Ne jamais changer `APP_ENCRYPTION_KEY` : les
identifiants de fournisseurs stockés en base deviendraient illisibles.

Mail, connexion Google, clés LLM et token Telegram se règlent dans l'app (god mode),
pas ici.

## Hors du dépôt, sur le serveur

- `/root/itsaplan/.env` : secrets de l'app (réécrit à chaque déploiement).
- Volumes Docker `itsaplan_postgres-data`, `itsaplan_minio-data`, `itsaplan_db-backups`.
- `/root/.itsaplan-backup.env` et `/etc/cron.d/itsaplan-backup` (sauvegardes).
- Le bloc Caddy dans RaveTycoon.

## Sauvegardes

Chaque nuit à 03:00 UTC, `deploy/backup.sh` (via `hub-run itsaplan-backup`, visible sur
hub.jimmydore.fr) envoie vers `r2:hetzner-backups/itsaplan/<YYYYMMDD_HHMMSS>/` :

- `itsaplan.dump` : `pg_dump -Fc` pris dans `itsaplan-postgres` ;
- `attachments/` : le bucket `planner-attachments` lu par l'API S3 de RustFS.

Rétention 365 jours, Slack seulement en cas d'échec. Log : `/var/log/itsaplan-backup.log`.
Lancer à la main : `ssh hetzner /root/itsaplan/deploy/backup.sh`.

### Restaurer

```bash
ssh hetzner
cd /root/itsaplan
R2=r2:hetzner-backups/itsaplan/<YYYYMMDD_HHMMSS>
docker run --rm --env-file /root/.itsaplan-backup.env -v /root:/out rclone/rclone:1 \
  copyto "$R2/itsaplan.dump" /out/itsaplan-restore.dump

docker compose stop itsaplan-web itsaplan-api itsaplan-worker itsaplan-bot
docker exec -i itsaplan-postgres pg_restore -U itsaplan -d itsaplan --clean --if-exists \
  < /root/itsaplan-restore.dump

# Pièces jointes : même remote rustfs que backup.sh (identifiants tirés de .env).
docker run --rm --network itsaplan_default --env-file /root/.itsaplan-backup.env \
  -e RCLONE_CONFIG_RUSTFS_TYPE=s3 -e RCLONE_CONFIG_RUSTFS_PROVIDER=Other \
  -e RCLONE_CONFIG_RUSTFS_ENDPOINT=http://itsaplan-minio:9000 \
  -e RCLONE_CONFIG_RUSTFS_FORCE_PATH_STYLE=true \
  -e RCLONE_CONFIG_RUSTFS_ACCESS_KEY_ID="$(sed -n "s/^S3_ACCESS_KEY_ID='\(.*\)'/\1/p" .env)" \
  -e RCLONE_CONFIG_RUSTFS_SECRET_ACCESS_KEY="$(sed -n "s/^S3_SECRET_ACCESS_KEY='\(.*\)'/\1/p" .env)" \
  rclone/rclone:1 copy "$R2/attachments/" rustfs:planner-attachments

docker compose up -d
rm /root/itsaplan-restore.dump
```

## Premier compte

Le premier compte inscrit devient admin de l'instance. Ensuite : **Authentication →
registration mode → invite only**.
