# OpenAether-infra

> **Store Anywhere, Run Anywhere.**
> Un cluster Talos idempotent sur n'importe quel environnement — local (Docker),
> on-prem (Proxmox) ou cloud (Scaleway/OVH/Outscale) — avec un seul socle figé :
> **Cilium**. Les applications sont un choix distinct, dans `OpenAether-apps`.

🇬🇧 [English version](README.md)

## Par où commencer

Deux profils différents arrivent ici, et ils ne cherchent pas la même page.

**Vous voulez un cluster.** Celui qui ne demande ni compte ni credentials est
`task local-up`, un cluster Talos de six nœuds dans Docker ; au Talos 1.14.8 livré,
il demande un noyau d'hôte 6.15 ou plus récent (#291), et `task local-up` refuse en une seconde un hôte en dessous.
Puis [Démarrage rapide](#démarrage-rapide) pour un cloud, ou
[`docs/first-cluster.fr.md`](docs/first-cluster.fr.md) pour la version pas à pas,
de la machine nue à un cluster qu'on rejoint, met à jour et détruit.

**Vous voulez contribuer.** [`CONTRIBUTING.md`](CONTRIBUTING.md) porte les règles
qui ne se devinent pas — ce qui compte comme preuve, les quatre barreaux qu'un
changement doit gravir, et comment se signe un commit écrit avec une IA. Le
travail ouvert est dans [les issues](https://github.com/dis-bzh/OpenAether-infra/issues), et chacune
nomme le barreau qu'elle exige : `task test` et `mocked` sont celles qu'on peut
fermer sans compte cloud.

## Version

**Version courante : 0.6.2**, une version de correctifs de la 0.6.1 (associée à OpenAether-apps 0.6.2) : Zitadel s'installe de nouveau sur un cluster neuf (les 0.6.0 et 0.6.1 ne l'installent pas), et `cluster-verify` échoue quand une application n'est pas installée. Voir `[0.6.2]` dans `CHANGELOG.md`. Aucune garantie ni support. Avant : 0.6.1, une version de correctifs de sécurité de la 0.6.0 (associée à OpenAether-apps 0.6.1) : Cilium 1.20.6 et les images corrigées pour la CVE-2026-37236. **Monter Cilium en place coupe tout le trafic L7** : lire `[0.6.1]` dans `CHANGELOG.md` et `docs/upgrade.md` d'abord. Aucune garantie ni support. Avant : 0.6.0, la version « enterprise » (associée à OpenAether-apps 0.6.0) : un puits d'audit hors cluster et son guetteur, des paires de clés en lecture seule pour le vérificateur de sauvegardes, CNPG 1.31, Talos 1.14.8 et Kubernetes v1.37.4. Mesuré une fois par cloud, Outscale sur une pile réduite, aucune mise à jour d'un cluster existant lancée. Voir `[0.6.0]` dans `CHANGELOG.md` pour ce qui a été prouvé ou non. Mise à jour depuis la 0.5.2 seulement. Avant : 0.5.2, un correctif de la 0.5.1 (associée à OpenAether-apps 0.5.2) : `git_commit` épingle les apps par commit, `infra-apply` refuse un plan qui créerait un nœud, les tunnels Talos tiennent au-delà de 10 nœuds, flux2 2.10.1 (jamais lancé sur un cluster). Voir `[0.5.2]` dans `CHANGELOG.md` pour ce qui est prouvé et ce qui ne l'est pas. Mise à jour depuis la 0.5.1 seulement. Avant elle : 0.5.1, un correctif de la 0.5.0 (associée à OpenAether-apps 0.5.1) : un ajout de nœud ne touche plus les nœuds existants, la liste d'autorisation du répartiteur applicatif Scaleway s'installe en une passe, les nouveaux bastions sont en Ubuntu 24.04, les membres des répartiteurs OVH forment un ensemble par pool, `task backup-final`, et `cluster-security` interroge le cluster. Aucun pin Talos, Kubernetes, Cilium ou Flux ne bouge. Voir `[0.5.1]` dans `CHANGELOG.md` pour ce qui est prouvé et ce qui ne l'est pas. Mise à jour depuis la 0.5.0 seulement.

**0.5.0** (publiée le 2026-11-15 ; `CHANGELOG.md`, `[0.5.0]`) : une version de performance et de dimensionnement, 3 workers (un par zone) d'un type plus gros au lieu de 4, nouvel essai borné d'une rupture de stock chez le fournisseur, correctifs de vérification OVH, Kubernetes v1.37.2.

**0.3.0** (publiée le 2026-10-19 ; `CHANGELOG.md`, `[0.3.0]`) — une vague de durcissement, chaque option désactivée par défaut, et un disque système de 50 Go par défaut sur Scaleway. C'est la moitié infra du couple avec OpenAether-apps 0.3.0 (les mises à jour de composants sont dans le dépôt apps). Elle suit les recommandations de l'ANSSI autant que possible et ne revendique aucune conformité à un document de l'ANSSI. Exécutée sur de vrais clouds une fois, à la main ou par script, sur Scaleway, OVH et Outscale (labs 11 à 15c) ; l'historique n'est pas signé pour l'instant. Le CHANGELOG liste les limites connues et ce qui n'a pas été exécuté.

**0.2.1** (correctif) — pas de nouveau périmètre. C'est la moitié infra du couple avec OpenAether-apps 0.2.0 : seeding Day-1 sans
jeton root, un bucket dédié à Loki, une vérification de langue partagée avec les apps et la documentation Day-1 corrigée. Elle a été exécutée une
fois à la main (Scaleway et OVH avec le tag apps 0.2.0 tel qu'épinglé, Outscale avec le profil réduit des apps sur une branche) ; voir `CHANGELOG.md` pour ce qui a été observé ou non. Un cluster construit par la
0.2.0 (apps 0.1.0) ne peut pas y être migré sur place.

**0.2.0** — le même périmètre que la 0.1.0 et rien au-dessus : Talos et Cilium,
Flux désactivé, pas de CAPI, pas d'applications. Elle ajoute ce qui suit le
déploiement : Talos v1.14.2 et Kubernetes v1.37.1 comme pin par défaut, des
upgrades en place vers ceux-ci, des nœuds ajoutés et retirés sur un cluster
vivant, un contrôle de l'emplacement des control planes, et un cluster reconstruit
sur un second cloud depuis son réplica. Les preuves, toutes sur cloud réel, à la
main, et aucune sans surveillance : les upgrades, l'ajout et le retrait de nœuds
entre le 2026-10-02 et le 2026-10-04, et la reconstruction le 2026-10-05. Les
2026-10-10 et 2026-10-11, Scaleway, OVH et Outscale ont chacun été déployés depuis
un état vide au code de la release, `cluster-verify` a passé, un second
`cluster-up` n'a rien changé, et le teardown a été vérifié contre l'API du provider
(sur Outscale, le Net bloqué de #43 est toujours là). Le second déploiement d'OVH
s'est d'abord arrêté sur un control plane figé à son premier boot (#49) ; un hard
reboot Nova de ce nœud et la même commande ont mené le déploiement au vert.

**0.1.0** — publiée le 2026-08-20 en pré-version. Infrastructure seule. Cinq
choses et rien d'autre :
déployer, un cluster HA sain (Talos + Cilium), l'idempotence, les upgrades
Kubernetes et Talos, et un état OpenTofu chiffré côté client dans S3 avec un
réplica optionnel chez un second provider. kubeconfig et talosconfig sont
traités pareil.

Flux est présent dans le code et **désactivé** (`deploy_flux = false`) ; il
redevient un choix utilisateur dans une version ultérieure. Tous les tags et
toutes les releases 1.x ont été supprimés et aucun n'a jamais tourné — **la
0.1.0 est la première version qui livre quelque chose de prouvé**.

**Statut honnête**, mesuré sur des comptes réels — trois clouds, les mêmes cinq
piliers sur chacun. Scaleway depuis un compte vide le 2026-08-19 : déploiement
en 8 min 50 pour 72 ressources, `cluster-verify` 11/11, idempotence 3/3,
Kubernetes v1.36.2 → v1.36.3 puis Talos v1.13.7 → v1.13.8, confirmés sur 6/6
nœuds par l'API Talos de chaque nœud. OVH le même jour, Outscale le 2026-08-20.
Un upgrade n'est pas transparent : coupure d'apiserver la plus longue 5 s sur
Scaleway, 7 s sur OVH, 8 s sur Outscale. La montée que la 0.2.0 ajoute a été lue
le 2026-10-03, hors 0.1.0 : les trois clouds sont montés à Talos v1.14.2 et
Kubernetes v1.37.1, `cluster-verify` 13/13, sous le provider Talos 0.11 et non le
0.12.0 que la 0.2.0 épingle (la montée depuis un cluster 0.1.0 a été refaite sous 0.12.0 sur les trois clouds le 2026-10-06,
`CHANGELOG.md`, Validated), avec les control planes répartis sur trois zones sur
OVH et Outscale (le contrôle des domaines de panne, #38 ; l'avertissement 2+1 des
deux zones de Scaleway n'a jamais été lu que dans un test mocké), la plus longue
coupure d'API 1 à 3 s à l'étape Talos et 2 à 10 s à l'étape Kubernetes, plus longue
sur un cluster Outscale bâti par la 0.1.0 (`CHANGELOG.md`, Known limits). Chiffres
et dates :
[`docs/status.md`](docs/status.md).
Proxmox n'a **jamais été appliqué sur matériel réel**.

**Non prouvé, et non revendiqué :** une exécution sans surveillance d'une
quelconque voie ; un roll de control plane sans aucune sonde en échec (#42) ; le
retour arrière d'un upgrade (#270) ; le rôle `workload` sur n'importe quel cloud ;
l'ajout de workers, et Longhorn et CNPG pendant un retrait de nœud, sur OVH et
Outscale ; le failover sur toute paire autre qu'OVH vers Scaleway, qui fut une
reconstruction à un control plane et un worker, sans le contenu d'etcd ;
`deploy_flux = true` au-delà d'un déploiement (Scaleway, rôle management, 2026-10-12) terminé
en 201 sur l'assertion `flux-system` et qui n'a atteint toutes les Kustomizations Ready qu'après le
semis manuel d'OpenBao : ni second `cluster-up`, ni upgrade, ni rôle `workload`, ni autre cloud, ni
exécution sans surveillance. Chacun avec son barreau :
[`CHANGELOG.md`](CHANGELOG.md), Known limits.

Points ouverts :
[les issues ouvertes](https://github.com/dis-bzh/OpenAether-infra/issues).

## Architecture

```
Un cluster Talos autonome (socle figé : Cilium)
  └── PLUS TARD, une pioche modulaire dans OpenAether-apps (scripts/pick.py) :
      OpenBao, ESO, cert-manager/PKI, Istio ambient, gateway, CNPG,
      Longhorn, observabilité, Zitadel, Kyverno, backups restic…

Surcouche OPTIONNELLE — cluster de management (CAPI pioché) :
  Management (hub) ──CAPI+Talos──▶ clusters clients (kubeception)
                    ──Flux kubeConfig──▶ Cilium+Flux injectés à distance,
                    puis chaque enfant réconcilie SON profil git (gitception)
```

**Principe de conception** : le cluster de management n'est **pas** sur le
chemin de données des clients. S'il devient indisponible, les workloads
continuent de tourner — chaque enfant a son propre Flux.

## Deux façons d'amorcer le premier cluster

| Voie | Quand | Ce qu'elle crée |
|---|---|---|
| **OpenTofu** (défaut) | Tous les cas courants | Tout le substrat : réseau, routeur, security groups, LB, bastion, volumes, buckets S3 — puis Talos |
| **CAPI** (optionnel) | On veut un management décrit comme les autres clusters, et l'outillage day-2 de CAPI | Un cluster jetable crée le management, qui devient ensuite autogéré (`clusterctl move`) |

La voie CAPI **ne remplace pas** OpenTofu : sur OVH, l'essentiel de ce
qu'OpenTofu crée n'est pas une instance de calcul. C'est une surcouche optionnelle
et **OpenTofu ne déploie aucun CAPI** : avec `deploy_flux = true`, le profil `management`
des apps installe l'opérateur CAPI, ses providers et ORC (quatre Kustomizations ; Running
1/1, 0 redémarrage au lab du 2026-10-12, apps 0.1.0), et aucun cluster enfant n'existe tant qu'un
fichier de `apps/clusters/` n'est pas activé. La procédure de pivot depuis un cluster
jetable est conservée comme option : **[docs/capi-bootstrap.fr.md](docs/capi-bootstrap.fr.md)**.

## Statut des couches

| Couche | Technologie | Statut |
|--------|-------------|--------|
| **IaC** | OpenTofu 1.13.x | ✅ |
| **OS** | Talos Linux v1.14.x (immuable) | ✅ |
| **CNI** | Cilium 1.20.6 (WireGuard) | ✅ livré, manifeste inline — toute la plateforme de cette version |
| **GitOps** | Flux v2.10.2 | ⬜ code présent, `deploy_flux = false` — redeviendra un choix dans une version ultérieure |

Tout le reste — secrets, PKI, mesh, base de données, stockage, identité,
observabilité, policy, Cluster API — vit dans
[`OpenAether-apps`](https://github.com/dis-bzh/OpenAether-apps) et n'est **pas
déployé par cette version**. Les versions que ce tableau listait étaient celles
de cet autre dépôt, et aucune chaîne de caractères ici ne pouvait les confirmer.

## Providers

Même contrat pour tous (`modules/providers/provider-contract.md`) — le stack
Talos/cluster est provider-agnostique. Détail : `docs/deployment-test-matrix.fr.md`.

| Provider | Statut | Région / cible | Notes |
|----------|--------|----------------|-------|
| **Scaleway** | ✅ cinq piliers mesurés le 2026-08-19, la montée en 1.14 le 2026-10-03 | fr-par | Implémentation de référence ; déploiement, vérification, idempotence et les deux upgrades. Mesuré sur 2 zones, et sur 3 (2026-10-10, depuis un état vide) |
| **OVH** | ✅ les mêmes cinq, le même jour, et la montée en 1.14 le 2026-10-03 sur trois zones | EU-WEST-PAR (OpenStack) | LB Octavia, floating IPs, routeur SNAT, réseau privé. Un control plane peut rester `ACTIVE` alors qu'il est mort, dès son premier boot (#49 : vu les 2026-10-06 et 2026-10-10, cause inconnue, un hard reboot Nova le relève) |
| **Outscale / Numspot** | ✅ les mêmes cinq, mesurés le 2026-08-20, et la montée en 1.14 le 2026-10-03 sur trois subregions | eu-west-2 | Redéployé sur un **Net neuf** après un timeout interne du service LBU en amont, qui en avait laissé un coincé en `provisioning` (demande 399530, close). Deux cicatrices : un Net créé avant ce correctif refuse toujours la suppression et seul le provider peut le lever (#43 ; tant qu'il existe, `purge-orphans` ne peut pas finir propre ici), et son object store ignore `If-None-Match`, donc le verrou d'état `use_lockfile` est délibérément désactivé ici |
| **Proxmox (on-prem)** | 🧪 code-complet, testé unitairement — **jamais appliqué en réel** | PVE mono/multi-hôte | VIP Talos (pas de LB managé), NAT/DNAT nftables, prérequis manuels |
| **Local (Docker)** | ⚠️ validé le 2026-08-24 à Talos 1.13.9 ; au 1.14.2 livré, il demande un noyau d'hôte 6.15 ou plus récent (#291) : il n'a pas démarré sur les deux hôtes en noyau 6.12 essayés et a démarré sur un runner hébergé (noyau 6.17) à 1 CP + 1 worker (2026-10-11) | WSL2 / Docker | 3 CP + 3 workers, quorum etcd, Cilium — preuve sans credentials de `modules/talos` |

## Structure du dépôt

```
infrastructure/opentofu/
  cluster/        # racine cluster (management + workload) ; envs/ = un tfvars par cluster
  talos-image/    # constructeur d'image, state à part
  opentofu-local/ # racine Docker locale, réutilise modules/talos
  modules/talos/  # secrets, config, bootstrap — provider-agnostique
  modules/providers/{scw,ovh,outscale,proxmox,local}/   # provider-contract.md = le contrat
scripts/
  bootstrap/  # cycle de vie (rare)
  ops/        # exploitation : fleet-down, edge-down, rolling-replace, etcd-snapshot,
              # preflight-quotas, check-cilium-parity, purge-orphans…
  internal/   # appelés par le Taskfile
```

Les manifests Kubernetes vivent dans
[dis-bzh/OpenAether-apps](https://github.com/dis-bzh/OpenAether-apps).

## Démarrage rapide

> **Première fois ?** Lis plutôt **[docs/first-cluster.fr.md](docs/first-cluster.fr.md)** :
> le même chemin, pas à pas, avec chaque valeur à fournir, ce que crée chaque
> commande, ce qui te dit qu'elle a marché, et la liste honnête de ce qui n'est
> pas encore prouvé. Ce qui suit est la forme courte, pour qui l'a déjà fait.

### Prérequis

```bash
./scripts/setup.sh          # tofu, talosctl, kubectl, task, helm, yamllint…

# Pour le CLOUD uniquement — le test local n'a besoin d'aucun credential.
cp .env.example .env.sh     # puis l'éditer
source .env.sh              # git-ignoré ; contient aussi TF_VAR_encryption_passphrase
```

⚠️ **Toujours `source .env.sh` avant un `task` qui touche au cloud.** Sans lui,
`tofu` réclame `var.encryption_passphrase` en interactif et la commande échoue —
y compris un teardown, qui peut alors sembler réussi sans rien détruire.

### Cluster local (Docker — sans cloud ni credentials)

Monte un vrai cluster Talos **3 control planes + 3 workers** dans Docker, sur le
**même `modules/talos/` qu'en production**. Dernier passage réussi à 3 + 3 : Talos 1.13.9,
2026-08-24 ; au 1.14.2 livré, il demande un noyau d'hôte 6.15 ou plus récent (#291) : il n'a pas démarré sur les deux hôtes en noyau
6.12 essayés et a démarré sur un runner hébergé (noyau 6.17) à 1 control plane + 1 worker (2026-10-11).

```bash
task local-up        # déploiement complet
task local-status    # membres etcd + nœuds + Flux
task local-down      # destruction (conteneurs + volumes + state)
```

⚠️ **Sous Windows/WSL2** : Hyper-V réserve des blocs de ports au-dessus de
49152, et ces blocs bougent au redémarrage. La base des ports hôte est donc
paramétrable (`talos_api_port_base`, défaut 45000). Diagnostiquer avec
`netsh.exe int ipv4 show excludedportrange protocol=tcp`.

### Cluster de management (cloud)

```bash
source .env.sh

cp infrastructure/opentofu/cluster/envs/management-scaleway.tfvars.example \
   infrastructure/opentofu/cluster/envs/management-scaleway.tfvars
```

Six champs n'ont pas de valeur par défaut et le déploiement ne démarrera pas sans
eux. Tout le reste de l'exemple a déjà une valeur qui fonctionne.

| champ | quoi mettre dedans |
|---|---|
| `environment` | `dev` ou `prod` — rien d'autre n'est accepté. Il nomme les buckets et les ressources, et `prod` exige en plus que `s3_replica_endpoint` soit sur un **autre** provider : `task cluster-up` refuse avant de dépenser s'il est sur l'endpoint ou le cloud du primaire, sauf si le nom du cluster a déjà un objet d'état (il avertit alors seulement avant la dépense, puis échoue à son étape de vérification) |
| `admin_ip` | ton IP publique en CIDR. C'est la liste d'autorisation SSH **et** l'ACL du LB apiserver |
| `s3_primary_endpoint` / `s3_primary_region` | le S3 du tfstate chiffré, chez le **même** provider que le cluster (ex. `https://s3.fr-par.scw.cloud` / `fr-par`) |
| `s3_replica_endpoint` / `s3_replica_region` | le S3 de la **copie de sauvegarde**. En production, chez un **autre provider** — un état qu'on ne peut lire que depuis le cloud qui vient de tomber n'est pas une sauvegarde. Il s'ouvre avec les clés `<PU>_AWS_*` de CE cloud-là : un réplica Outscale lit `OUTSCALE_AWS_*` |

Et `bastion_ssh_keys` : la moitié **publique** de la clé que tu passeras en `KEY=`.
Les deux forment une paire, et `task cluster-up` refuse de démarrer si elles ne
correspondent pas — avant toute dépense. `git_repo_url` + `git_ref` ne comptent
que si tu actives `deploy_flux` (désactivé) et utilises ton propre fork
d'OpenAether-apps ; les défauts pointent sur le nôtre, et son `apps/clusters`
n'est pas le tien.

```bash
# Quotas : OVH et Outscale uniquement — le script ne couvre pas Scaleway.
# Sur Scaleway, vérifie la console : 3 control planes + 4 workers demandent
# 7 instances du type de ton tfvars, et un compte neuf peut être plafonné à 1.
task preflight-quotas PROVIDER=ovh

task cluster-up ROLE=management PROVIDER=scaleway KEY=~/.ssh/yourkey
```

`task cluster-up` est la commande unique, et elle est idempotente : elle construit
l'image Talos si le compte ne l'a pas, rend les manifests de bootstrap, applique
l'infrastructure, ouvre les tunnels et amorce Talos, puis interroge le cluster
(`task cluster-verify`) et échoue si le cluster dit non. Relance-la après avoir
corrigé une erreur, elle reprend. La CI ne la joue que contre des stubs
(`scripts/dev/test-cluster-up.sh`) ; un vrai passage se fait à la main. Les
étapes séparées (`task image-build`, `task infra-apply`, `task bootstrap-phase2`)
restent disponibles pour n'en piloter qu'une.

**Après le déploiement** : un cluster d'infrastructure seule n'a plus d'étape
jour-1, puisque `cluster-up` s'est terminé par `task cluster-verify` ; relance-la
seule à tout moment. Le parcours jour-1 de la plateforme applicative — escrow,
signature offline de la PKI, accès aux UIs — est
[docs/admin-access.fr.md](docs/admin-access.fr.md) ; il vaut pour tout cluster construit avec
`deploy_flux = true`, dont le DAG Flux ne converge pas avant que son § 3 (`scripts/ops/seed-openbao.sh`) ait tourné.

### Teardown

Deux commandes, toujours, et aucun drapeau ne les réduit à une. L'exception est un cluster dont le tfvars dit
`environment = "dev"` : `task teardown-all`, derrière un garde-fou ([docs/first-cluster.fr.md](docs/first-cluster.fr.md#8-détruire)).

```bash
source .env.sh
task cluster-down PROVIDER=ovh                                    # calcule, ne détruit rien
task cluster-down PROVIDER=ovh PLAN=destroy-management-ovh.tfplan APPROVE=auto
python3 scripts/ops/purge-orphans/ovh.py    # dry-run : vérifier qu'il ne reste rien
```

Même vocabulaire que `cluster-up`. `fleet-down` écarte toujours les enfants CAPI
d'abord, mais il lit désormais pourquoi la requête a échoué : des CRDs absents
signifient qu'il n'y en a aucun par définition, et il le dit. `--force-no-edges`
reste une porte de sortie pour un cluster qu'il n'arrive pas du tout à joindre.

⚠️ Les floating IPs pré-allouées hors OpenTofu ne partent pas seules.

### Cloud émulé (Feint — sans compte cloud, sans credentials)

Pointe les **vrais** providers Scaleway et Outscale vers un émulateur local de
leurs APIs. Un cran au-dessus du `tofu test` mocké : vrai HTTP, vrai décodage,
aucune facture.

```bash
task feint-up                        # démarre l'émulateur (binaire épinglé, checksum vérifié)
task feint-plan   PROVIDER=scaleway  # plan du VRAI root cluster, zéro credential
task feint-apply  PROVIDER=outscale  # cycle apply/destroy sur la fixture réduite
task feint-record PROVIDER=scaleway  # classe les opérations qu'on appelle et qu'aucun pack ne sert
task feint-down
```

⚠️ Ça ne prouve **pas** qu'un déploiement réel fonctionne — l'émulateur n'a ni
inventaire, ni load balancer, ni quotas. Cf.
[docs/emulated-cloud.fr.md](docs/emulated-cloud.fr.md).

### Contrôles statiques (sans cloud ni Docker)

```bash
task lint                # tofu fmt, YAML
task validate            # tofu validate
task test                # tofu test, mocké
task apps-validate       # intégrité du DAG Flux + profils pick.py à jour (demande ../OpenAether-apps à côté de ce dépôt)
task security            # contrôles de durcissement
```

## Documentation

| Fichier | Contenu |
|---|---|
| [docs/first-cluster.fr.md](docs/first-cluster.fr.md) | **Commence ici.** De la machine nue à un cluster joignable, upgradable et destructible — et ce qui n'est pas prouvé |
| [docs/admin-access.fr.md](docs/admin-access.fr.md) | Parcours jour-1 de la plateforme applicative : escrow, PKI offline, accès UIs, tests navigateur. **Inutile pour un cluster d'infrastructure seule** |
| [docs/capi-bootstrap.fr.md](docs/capi-bootstrap.fr.md) | Amorcer un management par CAPI et le rendre autogéré |
| [docs/deployment-test-matrix.fr.md](docs/deployment-test-matrix.fr.md) | Ce qui est validé, où, et comment |
| [docs/resilience.fr.md](docs/resilience.fr.md) | Perdre un nœud, un plan de contrôle ou une zone : ce qui survit, les commandes à lancer, les exercices et leurs critères de réussite |
| [docs/capacity.fr.md](docs/capacity.fr.md) | Ce qu'un cluster consomme par provider, et le plancher de taille |
| [docs/clea.fr.md](docs/clea.fr.md) | Ce que le rapport de dépendances épingle, et ce qu'un rapport vert peut affirmer |
| [docs/emulated-cloud.fr.md](docs/emulated-cloud.fr.md) | Tester Scaleway/Outscale contre un émulateur local — et les limites de l'exercice |
| [docs/upgrade.fr.md](docs/upgrade.fr.md) | Faire bouger Kubernetes et Talos sur un cluster qui doit rester debout |
| [docs/supply-chain.fr.md](docs/supply-chain.fr.md) | Providers et images de démarrage verrouillés, le SBOM, qui peut lancer le workflow cloud, rulesets en code |
| [docs/patching.fr.md](docs/patching.fr.md) | Le délai des correctifs, ce qui est épinglé, et les signaux qui disent qu'un correctif existe |
| [docs/support.fr.md](docs/support.fr.md) | Aucune garantie par défaut ; politique conditionnelle N et N-1, niveaux par provider, limite du séquestre à un détenteur, ce qu'une release publie, processus CVE/VEX |
| [docs/key-management.fr.md](docs/key-management.fr.md) | Chaque clé : période, impact si perdue ou fuitée, remplacement, effacement, écarts consignés (TLS-12, TLS-19) |
| [docs/incident-response.fr.md](docs/incident-response.fr.md) | Compromission suspectée, dans l'ordre : preuves, sauvegardes, confinement, tableau de rotation, point de restauration, registre |
| [docs/backup-policy.fr.md](docs/backup-policy.fr.md) | Par jeu de données : mécanisme, objectif RPO/RTO, rétention, destination, détenteur de clé, test de restauration, destruction ; ce qui n'est pas sauvegardé |
| [docs/audit-sink.fr.md](docs/audit-sink.fr.md) | La seconde copie, hors du cluster, verrouillée et chiffrée, du journal d'audit (classe A) : choix de placement et garanties, chemin des données, clés, comportement en panne, limites, critères de réussite du lab |
| [docs/availability-contract.fr.md](docs/availability-contract.fr.md) | Ce qui est promis, ce qui a été mesuré par fournisseur, et combien de fois (un chiffre vu une fois n'est pas un SLO) ; la toleration à donner aux applications clientes RWO |
| [docs/formal-models.fr.md](docs/formal-models.fr.md) | Modèles TLA+ de la reconstruction depuis une sauvegarde et du remplacement des control planes : ce qu'ils prouvent, et ce qu'ils ne peuvent pas dire |
| [docs/drill-plan.fr.md](docs/drill-plan.fr.md) | Plan du premier exercice de reprise après sinistre et du premier exercice d'incident (critères écrits avant le lab) |
| [docs/disaster-recovery.fr.md](docs/disaster-recovery.fr.md) | La chaîne de reprise ordonnée (OpenBao avant la base de Zitadel), prérequis, objectifs de temps, l'exercice annuel |
| [docs/security-architecture.fr.md](docs/security-architecture.fr.md) | Actifs, chemins d'administration et authentification de chacun, comptes privilégiés, écarts acceptés |
| [docs/network.fr.md](docs/network.fr.md) | Zones de confiance, plan d'adressage, les deux couches d'application, la matrice de flux (générée depuis le Terraform), lacunes connues |
| [docs/hardening.fr.md](docs/hardening.fr.md) | Talos par conception vs contrôles vs écarts écrits (BP-028, NT-007), et la routine de veille de vulnérabilités |
| [docs/threat-model.fr.md](docs/threat-model.fr.md), [docs/component-selection.fr.md](docs/component-selection.fr.md), [docs/audit-register.fr.md](docs/audit-register.fr.md) | Les menaces de la chaîne de livraison ; pourquoi chaque composant et le registre VEX ; audits et actions correctives |
| [docs/release-checklist.md](docs/release-checklist.md) | Ce qu'il faut lancer avant de taguer, dans l'ordre qui échoue le moins cher (anglais seulement) |
| [docs/status.md](docs/status.md) | **Source de vérité** : ce qui tourne, ce qui est mesuré sur un compte réel et depuis quand (anglais seulement ; le travail ouvert est dans les issues) |
| [CONTRIBUTING.md](CONTRIBUTING.md) | **À lire avant une première pull request** : ce qui compte comme preuve, les quatre barreaux, les trailers de commit, les contributions assistées par IA |

## Sécurité

| Contrôle | Mise en œuvre |
|----------|---------------|
| Aucune IP publique sur les nœuds | VPC seul, tunnel SSH via bastion |
| SSH bastion | Utilisateur dédié non privilégié, clé uniquement (root et mots de passe désactivés) |
| Chiffrement du state | AES-GCM + PBKDF2 côté client (`encryption{}`) avant S3 |
| Chiffrement des artefacts | gpg AES-256 authentifié côté client, + SSE S3 par-dessus |
| Réplication / DR | State et artefacts miroités vers un store `-backup` (prod : autre provider, credentials séparés) |
| Accès API Kubernetes | ACL du LB restreinte à `admin_ip` |
| Accès API Talos | Tunnel SSH uniquement (port 50000, jamais sur le LB) |
| Chiffrement inter-nœuds | Cilium WireGuard |
| Limites | `bastion-harden-check.sh` a tourné sur de vrais bastions chez les trois clouds (labs 15A, 15B et 16, 2026-10-17 et 18 : 37/37 chez Scaleway et OVH, 38/38 chez Outscale) ; le kubeconfig admin (`system:masters`) n'est pas révocable, et `task talosconfig-new`, qui délivre un talosconfig en lecture seule et à durée limitée, n'a tourné que sur un cloud réel, OVH ([docs/admin-access.fr.md](docs/admin-access.fr.md)) |

## Roadmap

| Version | Livrable | Statut |
|---------|----------|--------|
| **0.1.0** | Un cluster Talos + Cilium sur Scaleway, OVH ou Outscale, état et artefacts chiffrés, upgrades en place | ✅ publiée le 2026-08-20 (pré-version) |
| 0.2.0 | Talos v1.14 et Kubernetes v1.37 sur les trois clouds, ajout et retrait de nœuds sur un cluster vivant, le contrôle des domaines de panne | ✅ voir la section `[0.2.0]` de [`CHANGELOG.md`](CHANGELOG.md), qui dit aussi ce qu'elle ne revendique pas |
| 0.3.0 | Durcissement (optionnel), disque système de 50 Go par défaut, contrôles et outillage ; couple avec apps 0.3.0 | 🔜 empaquetée, en attente de l'accord du propriétaire : voir la section `[0.3.0]` du [`CHANGELOG.md`](CHANGELOG.md) |
| ensuite | Flux redevenu un choix utilisateur, puis la pioche modulaire dans `OpenAether-apps` | ⏳ prévu |
| plus tard | Surcouche CAPI : un cluster de management pilotant des enfants | ⏳ prévu |
| ouvert | Proxmox sur matériel réel, le failover cross-provider complet, le retour arrière d'un upgrade (#270), le Net Outscale que seul le provider peut supprimer | ⏳ |

## Licence

**OpenAether** est distribué sous [licence Apache 2.0](LICENSE). Le projet était
sous AGPLv3 plus tôt dans son histoire ; le changement est un assouplissement, donc
ce que vous déteniez déjà sous AGPLv3 le reste.

Source : **https://github.com/dis-bzh/OpenAether-infra**
