# Proposition : sauvegarde « push » chiffrée, sans budget

**Statut : proposition, rien n'est encore implémenté.** Les points encore ouverts sont listés à la fin.

## Contexte (décisions prises)

| Point | Réponse |
|---|---|
| Serveurs | **Un seul aujourd'hui** : `luffy` (`ichigo` n'existe plus). Le dispositif doit fonctionner **pour plusieurs serveurs** : en ajouter un ne demande pas de code |
| Budget | **Aucun** : pas de serveur de backup, pas d'abonnement de stockage |
| Ce qui tourne | Docker ; PostgreSQL ; Apache (configuration) ; **Vaultwarden** en Docker (base SQLite) ; documentation MkDocs ; bientôt Templify |
| Volume | ≈ 20 Go au total sur `luffy` (à mesurer avec `scripts/inventory.sh`) |
| Stockage | **Backblaze B2**, offre gratuite de 10 Go sans carte bancaire (voir « Où stocker ») |
| Restauration | **Automatique** : sur un serveur neuf, une commande remet les applications en marche, sans réinstaller les dépendances à la main. Donc on **garde** `.env`, `node_modules`, `vendor`, `.venv`… |

## Ce qu'on veut

| Besoin | Aujourd'hui | Cible |
|---|---|---|
| Ne pas dépendre du PC | Le PC doit être allumé à 1 h | Le serveur se sauvegarde **lui-même**, PC éteint |
| Bande passante du PC | Tout le disque transite à chaque fois vers le PC | Le PC ne reçoit rien (ou seulement les nouveautés, s'il garde une copie) |
| Place | ~1 archive complète par jour | Déduplication : un backup quotidien coûte la taille de ce qui a changé |
| Sécurité | Archives en clair, root SSH du PC vers le serveur | Chiffrement sur le serveur ; le stockage ne voit que des données chiffrées ; plus d'accès root entrant |
| Bases de données | Copie à chaud des fichiers PostgreSQL | Dump avant chaque backup |
| Alerte fiable | Le serveur s'alerte lui-même (muet s'il est en panne) | Alerte externe si **aucun** backup n'arrive |
| Restauration | Écrasement à chaud du `/` | **Automatique** sur un serveur neuf (script testé), ou d'un fichier / dossier à la demande |
| Coût | Électricité et disque du PC | **0 €** |

## Ce qu'on sauvegarde

Règle : **tout ce qu'il faut pour que les applications redémarrent telles quelles**, sauf ce qui se retélécharge automatiquement pendant la restauration.

| Élément | Sauvegardé | Pourquoi |
|---|---|---|
| PostgreSQL | **Dump** (`pg_dumpall`, non compressé) avant chaque backup ; pas les fichiers bruts | Les fichiers copiés à chaud peuvent être incohérents ; le dump est réimporté par le script de restauration |
| Vaultwarden | Dossier `data/` complet (`attachments/`, `sends/`, `rsa_key*`, `config.json`) + **copie cohérente de la base** `db.sqlite3` par `sqlite3 … ".backup …"` (ou `VACUUM INTO`) avant chaque backup, puis `PRAGMA integrity_check` sur la copie ; `icon_cache/` exclu (se reconstruit) | Coffre, clés de signature des sessions, pièces jointes, réglages de l'admin |
| Apache | `/etc/apache2`, `/etc/letsencrypt`, les `DocumentRoot` | Sites et certificats repartent sans `certbot` |
| Docker | Dossiers compose (`docker-compose.yml`, **`.env`**), volumes de données nommés ou montés | Les conteneurs se recréent à l'identique |
| Projets (MkDocs, Templify…) | Dossier complet, **y compris `.env`, `data/`, `node_modules`, `vendor`, `.venv`** et fichiers générés | Pas de `npm install` / `composer install` à refaire ; fonctionne même si une dépendance a disparu d'un registre |
| Système | `/etc`, `/root`, `/home`, `/opt`, `/srv`, `/usr/local`, crontabs, unités systemd, **liste des paquets** (`dpkg --get-selections`) et sources apt | Le script réinstalle les mêmes paquets puis remet la configuration |

**Exclu**, parce que la restauration le recrée seule :
- images et couches Docker (`/var/lib/docker`) : retéléchargées par `docker compose pull`. Condition : des versions d'image **épinglées** et disponibles sur un registre (une image construite localement doit être poussée, ou reconstructible par `docker compose build`) ;
- le système de base (`/usr`, `/boot`, `/var/lib/dpkg`…) : réinstallé à partir de la liste des paquets ;
- caches d'outils (`.npm`, `__pycache__`, `.mypy_cache`, `.pytest_cache`), journaux, swap.

Les dépendances (`node_modules`…) ne coûtent qu'une fois grâce à la déduplication : les nuits suivantes, seuls leurs changements partent. Le volume réel est donné par `scripts/inventory.sh`. Il devrait rester sous les 10 Go gratuits de B2 ; au-delà, B2 coûte ≈ 7 $/To/mois une fois un moyen de paiement ajouté.

## Restauration automatique

Pourquoi pas une image complète du disque (`/` entier) : elle impose un système de secours, le même partitionnement et la réinstallation du chargeur de démarrage. Elle est liée à la machine d'origine et fragile si l'hébergeur change de matériel ou de version. La méthode retenue, « système neuf + restauration de ce qui compte », s'automatise entièrement et se teste facilement.

`scripts/restore.sh`, lancé en root sur un serveur fraîchement installé (même distribution et même version que l'original) :

1. installe restic et lit le dépôt (le mot de passe restic et la clé B2 sont saisis ou fournis dans un fichier) ;
2. restaure les sources apt et réinstalle **les mêmes paquets** (`dpkg --set-selections` puis `apt-get dselect-upgrade`), dont Docker et Apache ;
3. restaure les fichiers, sans écraser ce qui est propre à la nouvelle machine : `/etc/fstab`, configuration réseau, identifiants matériels (liste explicite dans le script) ;
4. démarre les conteneurs de bases seuls, réimporte les dumps PostgreSQL, remet la copie de la base Vaultwarden ;
5. `docker compose pull && docker compose up -d` pour chaque projet ; redémarre Apache ;
6. **vérifie** que chaque site et service répond (HTTP, `pg_isready`, conteneurs « healthy »), puis envoie le compte rendu sur Discord. Une étape en échec arrête le script avec un message clair, jamais un faux succès.

Options : `--snapshot <id>` pour restaurer une date précise, `--dry-run` pour afficher ce qui serait fait. Restaurer un seul fichier ou dossier reste possible à la main (`restic restore … --include <chemin>`).

**Test automatique** : chaque trimestre (ou après un changement de configuration), lancer `restore.sh` dans une **VM jetable** (VM locale sur le PC, ou petite VM à l'heure chez un hébergeur) et vérifier que tout répond. C'est la seule preuve que la sauvegarde est utilisable.

## Outil recommandé : restic + resticprofile

Sans budget, le stockage sera un **stockage objet gratuit compatible S3** (voir ci-dessous). Borg ne sait pas écrire directement dessus ; **restic** si.

- [restic](https://restic.net/) : chiffrement, déduplication, compression, un seul binaire, version 0.19 en 2026, nombreux stockages (S3, B2, SFTP, dossier local, rclone).
- [resticprofile](https://creativeprojects.github.io/resticprofile/) : fichier de configuration (TOML/YAML) qui décrit sources, exclusions, rétention, **commandes à lancer avant** (les dumps), **appels HTTP après succès ou échec** (Healthchecks, Discord), et génère le **timer systemd**.

Résultat : les ~250 lignes de bash actuelles sont remplacées par un profil d'une cinquantaine de lignes et un petit script de dumps.

> borgmatic reste un excellent choix si un jour un stockage Borg payant (Hetzner Storage Box, ~3,20 € HT/mois pour 1 To) devient acceptable : la structure de cette proposition ne change pas.

## Où stocker gratuitement

**Retenu : Backblaze B2.** 10 Go gratuits sans carte bancaire, un bucket et une clé par serveur sans limite de nombre (dans le total de 10 Go), clés aux droits précis. BorgBase est écarté à cause de sa limite de 2 dépôts gratuits, Cloudflare R2 parce qu'il exige un moyen de paiement.

| Stockage | Gratuit | Remarque |
|---|---|---|
| Cloudflare R2 (écarté : carte obligatoire) | 10 Go/mois de stockage, sortie (téléchargement) gratuite, 1 M d'écritures et 10 M de lectures par mois ; offre permanente | Compatible S3, donc restic directement. **Carte bancaire ou PayPal obligatoire** pour activer R2, même pour rester dans le gratuit : la consommation n'est pas plafonnée, le dépassement est facturé (≈ 0,015 $/Go/mois au-delà de 10 Go) |
| **Backblaze B2** (retenu) | 10 premiers Go, **sans carte bancaire** (page d'inscription Backblaze) ; plusieurs buckets possibles dans ces 10 Go | Backend natif restic (guide officiel Backblaze). Clés limitables à **un bucket**, à un préfixe et à des droits précis (ex. sans `deleteFiles`) ; **Object Lock** (fichiers non effaçables pendant une durée choisie) contre un serveur piraté qui voudrait effacer ses sauvegardes ; téléchargements gratuits jusqu'à 3× le volume stocké ; au-delà des 10 Go, ≈ 7 $/To/mois |
| **BorgBase** (hébergeur dédié aux sauvegardes) | 10 Go et 2 dépôts, **sans carte bancaire** (doc officielle) | Héberge des dépôts **restic** et Borg ; mode « ajout seul » (un serveur piraté ne peut pas effacer l'historique) ; payant à partir d'environ 2,50 $/mois au-delà. Limite de 2 dépôts gratuits = 2 serveurs |
| IDrive e2 | 10 Go (permanent ou essai : sources contradictoires) | Compatible S3 ; à vérifier avant de s'y fier |
| Google Drive / OneDrive via rclone | 15 Go / 5 Go avec le compte perso | Fonctionne (`restic -r rclone:…`) mais plus lent et quotas d'API ; solution de secours |

Écartés : Scaleway (plus de stockage gratuit permanent, seulement 750 Go pendant 90 jours), Wasabi (facture 1 To minimum), Hetzner Storage Box et rsync.net (payants, ≈ 3,20 € HT/mois pour 1 To chez Hetzner).
| Le PC | Disque existant | En **2ᵉ copie** seulement, voir ci-dessous |

### Règle 3-2-1 sans payer

1. **Les données** sur chaque serveur.
2. **Copie hors site, toujours à jour** : un dépôt restic chiffré par serveur sur Backblaze B2, alimenté chaque nuit par le serveur.
3. **Copie locale, quand le PC est allumé** (optionnelle) : le PC récupère seulement les nouveaux morceaux depuis B2 (`rclone sync` ou `restic copy`), par un timer qui rattrape le retard au démarrage. Quelques Mo par jour, plus de dépendance : si le PC reste éteint une semaine, rien n'est perdu.

## Sécurité

- **Mot de passe restic** : sans lui, les sauvegardes sont illisibles. Le garder **hors de Vaultwarden aussi** (copie papier ou second gestionnaire), sinon il est perdu en même temps que le serveur qui héberge Vaultwarden.
- Une clé B2 par serveur, limitée à **son** bucket : un serveur compromis ne peut ni lire ni effacer les sauvegardes des autres ; fichier de configuration et secrets en `chmod 600`, root seulement.
- Protection contre un serveur compromis qui effacerait ses sauvegardes : voir « Configuration de B2 » (clé sans droit d'effacement définitif, fichiers effacés conservés 30 jours) ; la copie sur le PC sert en plus de copie hors ligne.
- Plus aucun accès SSH root depuis le PC ; le workflow de déploiement par `git pull` disparaît.

## Supervision

- **Healthchecks.io** (gratuit jusqu'à 20 contrôles, un par serveur) : resticprofile signale début, succès ou échec. Si rien n'arrive dans le délai (serveur éteint, timer cassé…), Healthchecks alerte par e-mail ou Discord. Corrige le défaut B6 de l'existant.
- **Discord** : le webhook actuel, appelé en cas d'échec (et éventuellement de succès), chaque message préfixé par le nom du serveur.
- `restic check` chaque semaine, `restic check --read-data-subset=10%` chaque mois (attention aux quotas de lecture si le volume grossit).
- **Test de restauration** tous les trimestres : `restore.sh` complet dans une VM jetable (voir « Restauration automatique »).

## Plusieurs serveurs

Le dispositif est le même pour chaque serveur. **Seule la liste de ce qu'il faut sauvegarder change**, dans un petit fichier par serveur.

| Élément | Commun à tous | Propre à chaque serveur |
|---|---|---|
| Configuration resticprofile | `common.yaml` : exclusions, rétention, planification, appels Healthchecks et Discord | `servers/<nom>.yaml` : dossiers à sauvegarder, hérite du commun |
| Dumps de bases | `dump-databases.sh` détecte seul les conteneurs PostgreSQL et Vaultwarden, comme `inventory.sh` | rien |
| Stockage | même compte B2 | **un bucket** (`backup-<nom>`), **une clé** limitée à ce bucket, **un dépôt restic et son mot de passe** |
| Supervision | même webhook Discord | un contrôle Healthchecks |
| Secrets | même format | un fichier `/etc/backup/secrets.env` (root, `chmod 600`) sur chaque serveur, jamais dans git |

Ajouter un serveur :
1. `sudo ./scripts/inventory.sh` sur le serveur ;
2. créer `resticprofile/servers/<nom>.yaml` à partir du rapport ;
3. créer son bucket B2, sa clé et son contrôle Healthchecks (voir « Configuration de B2 ») ;
4. `sudo ./scripts/install.sh <nom>` (demande les secrets, initialise le dépôt, active le timer) ;
5. premier backup, puis test de restauration.

Restaurer : `sudo ./scripts/restore.sh <nom>` sur une machine neuve, qui peut porter un autre nom que l'originale.

Les 10 Go gratuits de B2 sont **partagés entre tous les serveurs** : l'inventaire de chacun dit s'il reste de la place.

## Configuration de B2

Pour chaque serveur (exemple `luffy`), à vérifier lors de la mise en place :

| Réglage | Valeur | Pourquoi |
|---|---|---|
| Bucket | `backup-luffy` (nom unique chez Backblaze : ajouter un suffixe si pris), **privé** | Un bucket par serveur |
| Chiffrement côté Backblaze | Activé (SSE-B2) | Couche en plus ; restic chiffre déjà tout avant l'envoi |
| Accès restic | **API compatible S3** (`s3:https://s3.<région>.backblazeb2.com/backup-luffy`) | Recommandé par la doc restic plutôt que le backend B2 natif |
| Clé d'application | Limitée au bucket `backup-luffy`, droits `listBuckets`, `listFiles`, `readFiles`, `writeFiles`, **sans `deleteFiles`** | Une suppression par le serveur ne fait que **masquer** le fichier, sans l'effacer définitivement |
| Règle de cycle de vie | Fichiers masqués supprimés après **30 jours** (`daysFromHidingToDeleting: 30`) | Libère la place après un `prune`, tout en laissant 30 jours pour récupérer des sauvegardes effacées par un serveur piraté. Le défaut « garder seulement la dernière version » ne laisse qu'un jour |
| Object Lock | Pas pour l'instant | La règle ci-dessus couvre le besoin plus simplement ; à reconsidérer après tests avec restic |

Points à tester avant la mise en service : qu'un `restic prune` fonctionne avec une clé sans `deleteFiles`, et que l'espace des fichiers masqués compte bien dans les 10 Go pendant les 30 jours (rétention à ajuster si la place manque).

## Ce que devient ce dépôt

```
resticprofile/
  common.yaml            # commun à tous les serveurs : exclusions, rétention, hooks, planification, supervision
  servers/
    luffy.yaml           # propre à luffy : dossiers à sauvegarder, hérite de common.yaml (sans secret)
scripts/
  dump-databases.sh      # dumps PostgreSQL (docker exec … pg_dumpall), copie SQLite de Vaultwarden, liste des paquets
  install.sh <serveur>   # installe restic/resticprofile, la config du serveur, le timer (idempotent)
  restore.sh <serveur>   # restauration automatique sur un serveur neuf, avec vérifications
  inventory.sh           # inventaire de ce qu'il faut sauvegarder (existe déjà)
  pc-sync.sh             # optionnel : copie des dépôts B2 de tous les serveurs sur le PC
docs/
  exploitation.md        # installer, restaurer, changer de stockage, en cas de sinistre
```

CI légère : `shellcheck` sur les scripts. Les anciens scripts restent consultables dans l'historique git.

## Migration proposée

1. **Mesurer** ce qui est vraiment à sauvegarder : `sudo ./scripts/inventory.sh` (voir ci-dessous).
2. Créer le compte B2, le bucket de `luffy` et une clé d'accès limitée à ce bucket ; créer son contrôle Healthchecks.
3. Écrire `dump-databases.sh`, `common.yaml` et `servers/luffy.yaml` ; `restic init` ; noter le mot de passe hors du serveur.
4. Premier backup à la main, puis activer le timer.
5. Écrire `restore.sh` et le **tester dans une VM jetable** jusqu'à ce que tout reparte seul.
6. Faire tourner l'ancien et le nouveau en parallèle deux semaines ; vérifier l'alerte en coupant volontairement un backup.
7. Retirer les crons, les anciens scripts, l'accès root SSH du PC et le workflow de déploiement.

## Mesurer avant de choisir

Le script `scripts/inventory.sh` fait l'inventaire, **en lecture seule**, de ce qui serait à sauvegarder sur le serveur, et en estime le volume :

```bash
sudo ./scripts/inventory.sh | tee inventaire.txt      # --no-db : sans interroger PostgreSQL
```

Il affiche :
- les disques et les dossiers système (`/etc`, `/root`, `/home`, `/opt`, `/srv`, `/var/www`, `/usr/local`, crontabs), avec le détail des plus gros sous-dossiers pour repérer ce qui se réinstalle ;
- la configuration Apache, les sites actifs et leurs `DocumentRoot` ;
- chaque conteneur Docker (y compris arrêté) : son dossier compose, ses volumes et montages. Les dossiers de données brutes des bases sont **exclus au profit d'un dump**, et Vaultwarden / Bitwarden officiel sont repérés avec la bonne méthode de sauvegarde ;
- la taille de chaque base PostgreSQL (une requête `SELECT` de lecture), dans Docker ou sur la machine ;
- les dépôts git, avec leur remote (identifiants masqués), le volume de leurs fichiers non versionnés (`.env`, `data/`…) et une alerte en cas de modifications non commitées ;
- ce qui est gardé pour une restauration automatique (dépendances installées, `.env`) et ce qui est exclu (`/var/lib/docker`, journaux, caches d'outils) ;
- une **synthèse** : la liste des chemins retenus et exclus, le total sans doublon, et une estimation compressée.

Le rapport ne contient aucun secret (pas de variables d'environnement, URL git masquées), mais des noms de chemins et de conteneurs : le relire avant de le partager.

## Questions encore ouvertes

1. Où sont les données Docker : volumes nommés ou dossiers montés (et lesquels) ?
2. Les sources MkDocs sont-elles toutes dans git ?
3. Le PC garde-t-il une 2ᵉ copie (recommandé, gratuit) ?

Sources : [restic](https://restic.net/), [resticprofile](https://creativeprojects.github.io/resticprofile/), [tarifs Cloudflare R2](https://developers.cloudflare.com/r2/pricing/), [calculateur R2](https://r2-calculator.cloudflare.com/), [tarifs Backblaze B2 (oct. 2026)](https://upstash.com/blog/backblaze-b2-pricing-explained-2026.md), [restic + R2](https://rohitkumarankam.pages.dev/blog/r2-restic-backups), [clés B2](https://www.backblaze.com/docs/cloud-storage-application-keys), [droits des clés B2](https://www.backblaze.com/docs/cloud-storage-application-key-capabilities), [restic + B2](https://backblaze.com/docs/cloud-storage-integrate-restic-with-backblaze-b2), [sauvegarde Vaultwarden](https://github.com/dani-garcia/vaultwarden/wiki/Backing-up-your-vault),  [BorgBase](https://www.borgbase.com/), [tarifs BorgBase](https://docs.borgbase.com/pricing), [stockage Scaleway](https://www.scaleway.com/en/docs/object-storage/faq/), [R2 et carte bancaire](https://community.cloudflare.com/t/why-using-r2-free-tier-involves-giving-card-info/945179), [inscription B2](https://www.backblaze.com/sign-up/cloud-storage-v2), [cycle de vie B2](https://www.backblaze.com/blog/backblaze-b2-lifecycle-rules/), [restic et fichiers masqués B2](https://forum.restic.net/t/pruning-an-s3-b2-repo-does-not-delete-any-files/6213), [Healthchecks.io](https://healthchecks.io/), [borgmatic](https://torsion.org/borgmatic/).
