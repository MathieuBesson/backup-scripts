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
| Ce qu'on sauvegarde | **Tout `/`, sauf une courte liste d'exclusions** : rien ne peut être oublié, même un paquet ou un fichier « planqué » |
| Restauration | **Automatique**, méthode « système neuf + restauration par-dessus » : une commande remet le serveur en marche, puis **compare son état à une photo prise au backup** |
| Système | `luffy` : **Ubuntu 22.04**. Une restauration se fait sur la même distribution et la même version, lue dans la photo d'état |
| Fréquence et rétention | **Une sauvegarde par nuit, à 3 h** (avec quelques minutes de décalage aléatoire) ; on garde **les 7 dernières sauvegardes quotidiennes**, sans hebdomadaires ni mensuelles |
| Installation sur le serveur | **Pas de git sur les serveurs** et dépôt privé : le serveur reçoit une archive autonome (voir « Installation sans git ») |
| Tests de restauration | Pas de VM de test régulière (aucun service gratuit fiable, voir « Tester sans payer ») : test partiel automatique chaque semaine sur le serveur, test complet dans une VM locale à la mise en service et après un gros changement |
| En cas de sinistre | **Fiche de secours** papier + copie dans un gestionnaire de mots de passe **hors de `luffy`** : mot de passe restic, adresse du dépôt, clé B2 de restauration, codes de secours du compte Backblaze |

## Ce qu'on veut

| Besoin | Aujourd'hui | Cible |
|---|---|---|
| Ne pas dépendre du PC | Le PC doit être allumé à 1 h | Le serveur se sauvegarde **lui-même**, PC éteint |
| Bande passante du PC | Tout le disque transite à chaque fois vers le PC | Le PC ne reçoit rien : il sort du dispositif |
| Place | ~1 archive complète par jour | Déduplication : un backup quotidien coûte la taille de ce qui a changé |
| Sécurité | Archives en clair, root SSH du PC vers le serveur | Chiffrement sur le serveur ; le stockage ne voit que des données chiffrées ; plus d'accès root entrant |
| Bases de données | Copie à chaud des fichiers PostgreSQL | Dump avant chaque backup |
| Alerte fiable | Le serveur s'alerte lui-même (muet s'il est en panne) | Alerte externe si **aucun** backup n'arrive |
| Restauration | Écrasement à chaud du `/` | **Automatique** sur un serveur neuf (script testé), ou d'un fichier / dossier à la demande |
| Coût | Électricité et disque du PC | **0 €** |

## Ce qu'on sauvegarde

Règle : **on sauvegarde tout `/` et on n'exclut que ce qui est connu pour être recréé seul.** Une liste de ce qu'il faut garder finit toujours par oublier quelque chose (un paquet installé à la main, un binaire dans `/opt`, une crontab, un fichier hors des dossiers habituels) ; une liste d'exclusions courte, non.

**Exclu** (liste complète, dans `common.yaml`) :

| Exclusion | Pourquoi c'est sans risque |
|---|---|
| `/proc`, `/sys`, `/dev`, `/run`, `/tmp`, `/mnt`, `/media`, `lost+found` | Systèmes de fichiers virtuels ou temporaires |
| `/var/lib/docker`, **sauf `/var/lib/docker/volumes`** | Images et couches : retéléchargées par `docker compose pull`. Les volumes (données) sont gardés |
| Dossiers de données brutes de PostgreSQL | Remplacés par un **dump** (`pg_dumpall`, non compressé) fait juste avant le backup |
| `db.sqlite3*` de Vaultwarden | Remplacés par une **copie cohérente** (`sqlite3 … ".backup"`), vérifiée par `PRAGMA integrity_check` |
| `/var/cache`, `/var/tmp`, fichier de swap, `icon_cache/` de Vaultwarden, caches d'outils (`.npm`, `__pycache__`, `.mypy_cache`, `.pytest_cache`) | Se recréent seuls |

Tout le reste est inclus : `/etc`, `/usr` (dont `/usr/local`), `/opt`, `/srv`, `/var/www`, `/var/lib`, `/home`, `/root`, `/boot`, les `.env`, `node_modules`, `vendor`, `.venv`… Les journaux (`/var/log`) sont gardés aussi : ils pèsent peu une fois compressés et servent après un incident. On ne sauvegarde qu'un système de fichiers à la fois (`--one-file-system`) ; un autre disque monté doit être ajouté explicitement.

Condition pour les images Docker exclues : des versions **épinglées** et disponibles sur un registre. Une image construite localement doit être poussée, ou reconstructible par `docker compose build` ; `inventory.sh` et la photo d'état les signalent.

Le système (`/usr` surtout) ajoute 2 à 4 Go bruts, qui se compressent et se dédupliquent bien. Le total réel est mesuré par `scripts/inventory.sh` ; il devrait rester sous les 10 Go gratuits de B2 (au-delà, ≈ 7 $/To/mois une fois un moyen de paiement ajouté). Chaque nuit n'ajoute que ce qui a changé.

## Photo de l'état du serveur

Avant chaque backup, `scripts/snapshot-state.sh` écrit dans `/var/backups/state/` (donc dans la sauvegarde) ce qui fait **fonctionner** le serveur :
- paquets apt avec leur version, sources apt, paquets installés autrement (snap, `pip`, `npm -g`, binaires de `/usr/local/bin` et `/opt`) ;
- services et timers systemd actifs, crontabs de tous les utilisateurs ;
- ports en écoute et processus associés ;
- conteneurs Docker (nom, image, empreinte exacte de l'image, état, ports) ;
- sites Apache actifs et la réponse HTTP de chacun ;
- utilisateurs et groupes, montages.

C'est la référence de la restauration : elle décrit à quoi le serveur doit ressembler une fois remis en marche.

## Restauration automatique

Méthode retenue : **système neuf + restauration par-dessus**. On n'écrit pas une image disque depuis un mode rescue : le partitionnement, le démarrage et le réseau restent ceux de la nouvelle machine, ce qui marche chez n'importe quel hébergeur.

`scripts/restore.sh <serveur>`, lancé en root sur un serveur fraîchement installé (même distribution et même version que l'original, Ubuntu 22.04 pour `luffy`) :

1. lit le dépôt avec le restic installé par la fiche de secours (le mot de passe restic et la clé B2 sont saisis ou fournis dans un fichier) ;
2. lit la photo d'état de la sauvegarde ; restaure les sources apt et installe **les mêmes paquets aux mêmes versions** quand elles sont encore disponibles (sinon il le signale) ;
3. restaure **tous les fichiers** par-dessus le système, sauf ce qui est propre à la nouvelle machine (liste explicite dans le script) : `/etc/fstab`, réseau (`/etc/network`, `/etc/netplan`, `/etc/systemd/network`, `resolv.conf`), cloud-init, `/boot` et modules du noyau, `machine-id` ;
4. démarre les conteneurs de bases seuls, réimporte les dumps PostgreSQL, remet la copie de la base Vaultwarden ;
5. `docker compose pull && docker compose up -d` pour chaque projet ; recharge systemd, réactive les services et timers de la photo, redémarre Apache ;
6. **reprend une photo d'état et la compare à celle de la sauvegarde** : paquet, service, timer, port, conteneur ou site manquant ou différent, réponse HTTP différente. Toute différence non attendue est listée et la restauration est déclarée **en échec**, avec le compte rendu sur Discord. Jamais de faux succès.

Options : `--snapshot <id>` pour restaurer une date précise, `--dry-run` pour afficher ce qui serait fait. Restaurer un seul fichier ou dossier reste possible à la main (`restic restore … --include <chemin>`).

Points délicats, à régler pendant les tests en VM : l'ordre paquets / fichiers (pour que la base de `dpkg` reste cohérente avec `/usr`), les versions de paquets qui ne sont plus téléchargeables, les différences attendues dans la comparaison (adresse IP, nom de noyau…).

### Tester sans payer

Aucun service gratuit et sans carte ne permet de lancer régulièrement une restauration complète :
- **GitHub Actions** (gratuit pour un dépôt privé, dans la limite des minutes) : la machine fournie a 14 Go de disque, moins que `luffy`, la virtualisation imbriquée n'y est pas prise en charge officiellement, et il faudrait confier à GitHub le mot de passe restic. Écarté ;
- les offres « toujours gratuites » des hébergeurs (Oracle, Google…) demandent une carte bancaire.

Dispositif retenu, gratuit :

| Test | Quand | Comment |
|---|---|---|
| **Partiel, automatique** | Chaque semaine, sur le serveur | `restic check`, puis restauration dans un dossier temporaire des dumps de bases, de la copie Vaultwarden et de la photo d'état ; vérifie que le dump PostgreSQL est complet et que la copie SQLite passe `PRAGMA integrity_check`. Échec signalé à Healthchecks et sur Discord |
| **Complet, manuel** | À la mise en service, puis après un gros changement (nouvelle version d'Ubuntu, nouveau service) | `restore.sh` dans une VM Ubuntu 22.04 jetable sur le PC (par exemple Multipass, gratuit), jusqu'à ce que la comparaison de la photo ne montre plus aucune différence |

Le test partiel prouve chaque semaine que le dépôt est lisible et que les données les plus précieuses (bases, mots de passe) sont restaurables ; le test complet prouve que la sauvegarde ne manque de rien. Le test complet de mise en service est obligatoire (règle 4 de `CLAUDE.md`).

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

### Copies

**Décision : pas de copie sur le PC.** Il y a donc deux copies, pas trois :

1. **Les données** sur chaque serveur.
2. **Une copie hors site, toujours à jour** : un dépôt restic chiffré par serveur sur Backblaze B2, alimenté chaque nuit par le serveur.

Risque accepté : la sauvegarde dépend d'un seul fournisseur et d'un seul compte. Il est réduit par :
- la double authentification sur le compte Backblaze, avec ses codes de secours rangés hors ligne ;
- la clé principale du compte jamais posée sur un serveur (chaque serveur n'a que sa clé limitée) ;
- la conservation 30 jours des fichiers effacés (voir « Configuration de B2 »), contre un serveur piraté ;
- le test de restauration partiel chaque semaine, qui prouve que le dépôt est lisible.

Une copie ponctuelle (téléchargement manuel du dépôt avant une grosse opération, par exemple) reste possible sans rien installer.

## Sécurité

- **Mot de passe restic** : sans lui, les sauvegardes sont illisibles. Il est sur la **fiche de secours** (papier) et dans un gestionnaire de mots de passe **hors de `luffy`**, jamais seulement dans Vaultwarden, qui serait perdu en même temps que le serveur.
- Une clé B2 par serveur, limitée à **son** bucket : un serveur compromis ne peut ni lire ni effacer les sauvegardes des autres ; fichier de configuration et secrets en `chmod 600`, root seulement.
- Protection contre un serveur compromis qui effacerait ses sauvegardes : voir « Configuration de B2 » (clé sans droit d'effacement définitif, fichiers effacés conservés 30 jours).
- Plus aucun accès SSH root depuis le PC ; le workflow de déploiement par `git pull` disparaît.

## Supervision

- **Healthchecks.io** (gratuit jusqu'à 20 contrôles, un par serveur) : resticprofile signale début, succès ou échec. Si rien n'arrive dans le délai (serveur éteint, timer cassé…), Healthchecks alerte par e-mail ou Discord. Corrige le défaut B6 de l'existant.
- **Discord** : le webhook actuel, appelé en cas d'échec (et éventuellement de succès), chaque message préfixé par le nom du serveur.
- `restic check` chaque semaine, `restic check --read-data-subset=10%` chaque mois (attention aux quotas de lecture si le volume grossit).
- **Test de restauration partiel** chaque semaine, complet à la mise en service et après un gros changement (voir « Tester sans payer »).

## Plusieurs serveurs

Le dispositif est le même pour chaque serveur : tout `/` sauf les exclusions communes. Le petit fichier propre à chaque serveur ne contient que **ses particularités** : autres disques à ajouter, exclusions en plus, identifiants de stockage et de supervision.

| Élément | Commun à tous | Propre à chaque serveur |
|---|---|---|
| Configuration resticprofile | `common.yaml` : exclusions, rétention, planification, appels Healthchecks et Discord | `servers/<nom>.yaml` : hérite du commun ; autres disques à ajouter, exclusions propres au serveur (rares) |
| Dumps de bases | `dump-databases.sh` détecte seul les conteneurs PostgreSQL et Vaultwarden, comme `inventory.sh` | rien |
| Stockage | même compte B2 | **un bucket** (`backup-<nom>`), **une clé** limitée à ce bucket, **un dépôt restic et son mot de passe** |
| Supervision | même webhook Discord | un contrôle Healthchecks |
| Secrets | même format | un fichier `/etc/backup/secrets.env` (root, `chmod 600`) sur chaque serveur, jamais dans git |

Ajouter un serveur :
1. `sudo ./scripts/inventory.sh` sur le serveur ;
2. créer `resticprofile/servers/<nom>.yaml` (souvent quelques lignes : l'inventaire dit s'il y a un autre disque à ajouter) ;
3. créer son bucket B2, sa clé et son contrôle Healthchecks (voir « Configuration de B2 ») ;
4. `make package SERVER=<nom>`, copier l'archive sur le serveur et lancer son `install.sh` (demande les secrets, initialise le dépôt, active le timer) ;
5. premier backup, puis test de restauration.

Restaurer : suivre la fiche de secours sur une machine neuve, qui peut porter un autre nom que l'originale.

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

## Installation sans git

Les serveurs n'ont ni git ni accès au dépôt (qui reste privé). Ce qu'il faut sur un serveur tient en quelques fichiers : la configuration resticprofile, les scripts de dumps, de photo d'état et de restauration, et les binaires restic et resticprofile.

1. Sur le PC : `make package SERVER=luffy` fabrique `dist/backup-luffy.tar.gz` : configuration commune et propre au serveur, scripts, binaires restic et resticprofile **à des versions épinglées et vérifiées par leur somme de contrôle** (la version d'Ubuntu 22.04, restic 0.12.1, est trop ancienne). Aucun secret dedans.
2. Copier l'archive sur le serveur (`scp`), la décompresser, lancer `sudo ./install.sh` : installe dans `/opt/backup`, demande les secrets (écrits dans `/etc/backup/secrets.env`, `chmod 600`), initialise le dépôt si besoin et active les timers. Relancer avec une nouvelle archive met à jour (idempotent).
3. Mise à jour : même chose, à la main. Les scripts changeront rarement ; pas de déploiement automatique, donc pas de clé SSH du serveur confiée à GitHub.

`/opt/backup` fait partie de `/`, donc **de la sauvegarde elle-même** : le jour d'un sinistre, il suffit de télécharger le binaire restic officiel, de restaurer `/opt/backup` depuis B2, puis de lancer `restore.sh`. Ni git, ni GitHub, ni ce dépôt ne sont nécessaires pour restaurer. C'est ce que décrit la fiche de secours.

**Ubuntu 22.04** : le support standard se termine en mai 2027. Activer **Ubuntu Pro** (gratuit pour un usage personnel, jusqu'à 5 machines) prolonge les mises à jour de sécurité jusqu'en 2032 ; sinon, prévoir la migration vers 24.04, suivie d'un test de restauration complet.

## Ce que devient ce dépôt

```
resticprofile/
  common.yaml            # commun à tous les serveurs : exclusions, rétention, hooks, planification, supervision
  servers/
    luffy.yaml           # propre à luffy : particularités (autres disques, exclusions en plus), hérite de common.yaml (sans secret)
scripts/
  dump-databases.sh      # dumps PostgreSQL (docker exec … pg_dumpall), copie SQLite de Vaultwarden
  snapshot-state.sh      # photo de l'état du serveur (paquets, services, ports, conteneurs, sites), avant chaque backup
  install.sh             # lancé sur le serveur depuis l'archive : installe dans /opt/backup, secrets, timers (idempotent)
  restore.sh             # restauration automatique sur un serveur neuf, avec vérifications
  test-restore.sh        # test partiel hebdomadaire (dumps, copie Vaultwarden, photo d'état)
  package.sh <serveur>   # fabrique dist/backup-<serveur>.tar.gz (appelé par make package)
  inventory.sh           # mesure du volume et repérage des gros dossiers (existe déjà)
docs/
  exploitation.md        # installer, mettre à jour, changer de stockage
  fiche-de-secours.md    # restauration après sinistre, à imprimer : utilisable sans ce dépôt
```

CI légère : `shellcheck` sur les scripts. Les anciens scripts restent consultables dans l'historique git.

## Migration proposée

1. **Mesurer** le volume et repérer les points d'attention : `sudo ./scripts/inventory.sh` (voir ci-dessous).
2. Créer le compte B2, le bucket de `luffy` et une clé d'accès limitée à ce bucket ; créer son contrôle Healthchecks.
3. Écrire `dump-databases.sh`, `snapshot-state.sh`, `common.yaml` et `servers/luffy.yaml` ; `restic init` ; noter le mot de passe hors du serveur.
4. `make package SERVER=luffy`, installation sur `luffy`, premier backup à la main, puis activation des timers ; remplir et imprimer la fiche de secours.
5. Écrire `restore.sh` et `test-restore.sh` ; **tester la restauration complète dans une VM Ubuntu 22.04 jetable sur le PC** en suivant la fiche de secours, jusqu'à ce que la comparaison de la photo d'état ne montre plus aucune différence.
6. Faire tourner l'ancien et le nouveau en parallèle deux semaines ; vérifier l'alerte en coupant volontairement un backup.
7. Retirer les crons, les anciens scripts, l'accès root SSH du PC, le workflow de déploiement et le clone git de `/opt/backup-scripts` sur le serveur ; supprimer les anciennes archives `.tar.gz` du PC après le test complet réussi.

## Mesurer avant de choisir

Le script `scripts/inventory.sh`, **en lecture seule**, mesure ce que contiendrait la sauvegarde (tout `/` sauf les exclusions) et signale ce qui demande une attention. Il ne choisit pas quoi garder.

```bash
sudo ./scripts/inventory.sh | tee inventaire.txt      # --no-db : sans interroger PostgreSQL
```

Il affiche :
- les disques, et **les autres disques montés**, que la sauvegarde ne traverse pas : à ajouter dans `servers/<nom>.yaml` s'ils contiennent des données ;
- chaque conteneur Docker (y compris arrêté) : ses montages, les dossiers de bases **exclus au profit d'un dump**, la taille des bases PostgreSQL (requête `SELECT` de lecture), les montages situés sur un autre disque, et les **images à risque** pour la restauration (construites localement, ou en `latest`) ;
- ce qui pèse le plus dans la sauvegarde, pour repérer des dossiers morts ;
- les logiciels installés **hors apt** (snap, `npm -g`, `pip`, `/usr/local/bin`, `/opt`) : sauvegardés, et suivis par la photo d'état ;
- les dépôts git, avec leurs `.env` et les modifications non commitées ;
- le volume des exclusions ;
- une **synthèse** : volume de `/`, des volumes Docker, des autres disques et des dumps, total et estimation compressée.

Le rapport ne contient aucun secret (pas de variables d'environnement, URL git masquées), mais des noms de chemins, de conteneurs et de logiciels : le relire avant de le partager.

## Questions encore ouvertes

1. Le PC qui hébergera la VM de test complet : quel système (pour choisir l'outil de VM) ?
2. Après l'inventaire : tout tient-il dans les 10 Go gratuits avec 7 sauvegardes quotidiennes et les fichiers masqués gardés 30 jours ?

Sources : [restic](https://restic.net/), [resticprofile](https://creativeprojects.github.io/resticprofile/), [tarifs Cloudflare R2](https://developers.cloudflare.com/r2/pricing/), [calculateur R2](https://r2-calculator.cloudflare.com/), [tarifs Backblaze B2 (oct. 2026)](https://upstash.com/blog/backblaze-b2-pricing-explained-2026.md), [restic + R2](https://rohitkumarankam.pages.dev/blog/r2-restic-backups), [clés B2](https://www.backblaze.com/docs/cloud-storage-application-keys), [droits des clés B2](https://www.backblaze.com/docs/cloud-storage-application-key-capabilities), [restic + B2](https://backblaze.com/docs/cloud-storage-integrate-restic-with-backblaze-b2), [sauvegarde Vaultwarden](https://github.com/dani-garcia/vaultwarden/wiki/Backing-up-your-vault),  [BorgBase](https://www.borgbase.com/), [tarifs BorgBase](https://docs.borgbase.com/pricing), [stockage Scaleway](https://www.scaleway.com/en/docs/object-storage/faq/), [R2 et carte bancaire](https://community.cloudflare.com/t/why-using-r2-free-tier-involves-giving-card-info/945179), [inscription B2](https://www.backblaze.com/sign-up/cloud-storage-v2), [cycle de vie B2](https://www.backblaze.com/blog/backblaze-b2-lifecycle-rules/), [restic et fichiers masqués B2](https://forum.restic.net/t/pruning-an-s3-b2-repo-does-not-delete-any-files/6213), [Healthchecks.io](https://healthchecks.io/), [borgmatic](https://torsion.org/borgmatic/), [machines GitHub Actions](https://docs.github.com/en/actions/concepts/runners/github-hosted-runners), [cycle de vie Ubuntu](https://ubuntu.com/about/release-cycle), [restic dans Ubuntu 22.04](https://packages.ubuntu.com/jammy/restic).
