# Jour 1 — initialisation admin après `task cluster-up` (management)

🇬🇧 [English version](admin-access.md)

Les opérations manuelles post-déploiement d'un cluster portant la **plateforme
applicative**, dans l'ordre : tout cluster construit avec `deploy_flux = true`. Un
cluster construit avec `deploy_flux = false` (le défaut) n'en exécute rien, et rien
de ce qui suit ne s'applique. Sur un cluster `deploy_flux = true`, `task cluster-up`
se termine au vert (le vérificateur exige alors Flux et le load balancer applicatif),
mais Flux reste sous son nombre complet de Kustomizations tant que le § 3 n'a pas
tourné : c'est attendu, et le § 3 est le remède.
Convention : `KC=infrastructure/opentofu/cluster/kubeconfig`.

OpenBao ne garde **ni root token ni clé de descellement dans un log ou un Secret
lisible** : il se descelle seul avec une clé statique, et ce que détiennent les
opérateurs, ce sont des parts de *recovery* (en production : chiffrées à leurs clés
PGP, via `openbao_recovery_pgp_keys`). Conception et runbooks :
`OpenAether-apps/apps/base/foundation/vault/README.md`. Cette page demande apps
0.1.1 ou plus ; un cluster encore sur apps 0.1.0 garde l'ancien bootstrap et les
anciennes instructions de l'infra 0.2.0.

Pour les commandes ci-dessous, le helper qui échange un token de ServiceAccount
contre un token OpenBao *dans le pod* (aucun token OpenBao ne traverse ton terminal) :

```bash
bao_admin() {
  kubectl --kubeconfig $KC -n foundation-vault create token openaether-admin --duration=15m \
  | kubectl --kubeconfig $KC -n foundation-vault exec -i openbao-0 -- sh -c \
      'BAO_TOKEN="$(bao write -field=token auth/kubernetes/login role=openaether-admin jwt=-)" exec bao "$@"' sh "$@"
}
```

## 1. Escrow (IMMÉDIAT)

Quatre choses hors du cluster, dans ton gestionnaire de mots de passe ou ton vault,
puis effacées des sorties locales. **Perdre la clé de seal fait perdre tous les secrets
d'OpenBao** : c'est la clé maîtresse de ses données.

| Quoi | D'où cela vient | Pourquoi |
|---|---|---|
| Clé de seal | `openbao-seal-key.gpg`, chiffrée pour au moins deux dépositaires (`task escrow`, ci-dessous) | DR d'OpenBao : un snapshot raft est chiffré par elle |
| Parts de recovery | `openbao-share-N.b64`, copiées par `task escrow` (chiffrées PGP : peuvent être rangées n'importe où) | root token de bris de glace et DR ; le Secret meurt avec le cluster |
| Password restic | `restic-password.gpg`, lu par le chemin de `bao_admin` et chiffré pour les mêmes dépositaires | sans lui, backups indéchiffrables le jour où OpenBao est perdu |
| `TF_VAR_encryption_passphrase` | déjà dans ton vault (deux endroits, `key-management.fr.md`) | tfstate (+ artefacts gpg + snapshots etcd, sauf si `TF_VAR_artifact_passphrase` est défini) |

`task escrow` (`scripts/ops/escrow-openbao.sh`) fait les trois premières et les **prouve**. Il faut un kubeconfig, les tunnels et `gpg` :

```bash
task escrow -- export --out ~/oa-escrow-$(date +%F) -r <custodian-a> -r <custodian-b>   # or --recipients-from-tfvars envs/management-<p>.tfvars
task escrow -- verify --from ~/oa-escrow-<date>      # each custodian, on their own machine, with their own key
task escrow -- attest --from ~/oa-escrow-<date>      # only after the proof: writes openbao-escrow-ack and the annotation
```

`export` refuse moins de deux clés distinctes (l'ordinateur d'une seule personne est un seul point de perte et une seule fuite), un répertoire dans un arbre git, un
répertoire non vide et un bootstrap de développement, et écrit à côté des fichiers un reçu de hachages (aucun secret). Avec plusieurs destinataires, **n'importe lequel**
ouvre la clé : cela survit à la perte d'une personne, pas à une fuite. Pour « aucun dépositaire seul ne peut l'ouvrir », découper la clé à la main (apps `vault/README.md`,
Day 0, étape 1 : ni `ssss` ni `gfsplit` n'ont été essayés sur cette plateforme) et la prouver avec `verify --key-file <les 32 octets bruts reconstitués des parts>` ;
cet outil ne découpe pas. `verify` reconstitue la clé depuis l'escrow seul et compare son sha256 avec le reçu **et** avec le Secret vivant, et fait de même pour le
password restic et les copies de parts ; une clé renouvelée est un MISMATCH, le cas que le CronJob apps ne voit pas. `attest` lance `verify`, puis écrit ce que le CronJob apps
`openbao-escrow-check` et le contrôle 4.7 de `cluster-security` lisent (le ConfigMap `openbao-escrow-ack` et l'annotation `openaether.io/escrowed-at`). C'est la parole de l'opérateur
appuyée sur un hachage : cela ne prouve pas que chaque dépositaire sait ouvrir sa copie, donc chacun lance `verify`. Refaire les trois après chaque rotation de la clé de seal (le runbook de rotation
supprime les deux enregistrements). Travailler si possible dans un répertoire en RAM, copier le résultat à ses places, et le garder hors du cluster et de tout dépôt. Non exécuté sur un cluster : `LAB-CHECKLIST.md`.

Un cluster sans `openbao_recovery_pgp_keys` est un bootstrap de **développement** : une
part en clair dans `openbao-recovery-dev`, étiquetée comme telle, qui ne peut pas devenir un bootstrap de production (réinitialiser).
N'y mets rien qui compte. `task cluster-up` vérifie, avant de facturer, que chaque clé a une sous-clé de chiffrement utilisable et affiche
son empreinte : compare-la à la tienne (`scripts/internal/check-openbao-keys.sh <fichier env>` lance la même vérification seule).

## 2. Signer l'intermediate PKI (débloque le HTTPS)

Le premier passage d'`openbao-vault-bootstrap` range le CSR (donnée publique) dans KV, car le Job et son log sont supprimés
une heure après sa fin et la signature hors ligne prend plus longtemps. Le lire avec l'assistant admin ci-dessus :
`bao_admin kv get -field=csr secret/pki/intermediate-csr > intermediate.csr`.
Le signer **hors ligne** avec la root CA, puis :

```bash
kubectl --kubeconfig $KC -n foundation-vault exec -i openbao-0 -- sh -c 'cat > /tmp/int.crt' < intermediate-signed.pem
bao_admin write pki/intermediate/set-signed certificate=@/tmp/int.crt
```

`openaether-tls` passe Ready seul et le listener 443 se programme.
Runbook : `OpenAether-apps/apps/base/foundation/vault/pki-root-offline-runbook.md`.

## 3. Semer les destinations de backup

**`source .env.sh && scripts/ops/seed-openbao.sh <provider>` fait tout ceci.** Il lui faut
les clés S3 du store primaire et, quand le réplica est chez un autre cloud, celles de ce
cloud (`<CLOUD>_BACKUP_AWS_*` : le réplica s'ouvre avec les clés de celui qui le détient),
et il lit `OA_SLACK_WEBHOOK_URL` / `OA_DEADMANSSWITCH_URL` (des placeholders sont semés,
avec un avertissement, s'ils manquent). Un hôte de chat ou de heartbeat autre que `hooks.slack.com` / `hc-ping.com` doit aussi
être posé en `alert_chat_host` / `alert_heartbeat_host` dans le tfvars, sinon la politique d'egress
d'Alertmanager le bloque (`OpenAether-apps/docs/alert-delivery.md`). Les buckets doivent **préexister** (restic ne les
crée pas), sur des providers différents en production : le bucket des backups applicatifs
`s3-<projet>-<provider>-backups-<env>` et son jumeau `-backup` ; le script annonce le premier.
`ensure-buckets.sh` crée cette paire dans tous les modes, `backup_immutability = off` compris (avec lui positionné, il versionne ou verrouille aussi les buckets : `backup-policy.fr.md`, section 3), et `task cluster-verify` échoue si le jumeau `-backup` manque.

Il est **create-only** : chaque secret est écrit avec `cas=0`, donc un re-run ne peut en
écraser aucun (une valeur changée n'échoue pas, elle casse ce qui tient l'ancienne). Son
identité est le ServiceAccount `openbao-seeder` : Kubernetes délivre un token de 10 minutes,
OpenBao l'échange dans le pod contre un token dont la policy `secret-seeder` peut **créer** les
cinq chemins ci-dessous et lire leurs métadonnées, rien d'autre. Ni le token ni une valeur
n'apparaît sur une ligne de commande ; le script affiche des chemins, jamais des valeurs. Le
password restic, les mots de passe des bases et la passphrase Longhorn ne sont **pas** semés
ici : `openbao-vault-bootstrap` les génère dans OpenBao et n'en affiche aucun.

Ce n'est pas du confort : sans ce semis, six Kustomizations restent not-Ready et le DAG
ne converge pas (mesuré sur Scaleway : 29 sur 35 tant que ce n'est pas semé, les 35 en
environ deux minutes après ; le lab a écrit les cinq chemins d'un coup, donc aucun chemin
seul n'a été isolé). Un déploiement n'est pas terminé tant que ceci n'a pas tourné.

```text
secret/backup/s3-primary                      endpoint bucket access_key secret_key
secret/backup/s3-replica                      endpoint bucket access_key secret_key   (les clés du cloud du réplica)
secret/observability/loki-s3                  endpoint bucket accessKey secretKey     (son propre bucket, `s3-<projet>-<fournisseur>-logs-<env>`, créé par `ensure-buckets.sh` ; ses propres clés si tu les donnes, voir ci-dessous)
secret/observability/alertmanager-slack       webhook-url   (sans lui Alertmanager ne démarre pas ; sur un cluster jetable, n'importe quelle valeur convient)
secret/observability/alertmanager-deadmansswitch   url      (le seul signal qui survit à la mort du cluster ; Slack seul ? retirer la route Watchdog de vm-customresources/vmalert.yaml, délibérément)
```

**Loki a son propre bucket (#302).** Le seed pointe `observability/loki-s3` sur `s3-<projet>-<fournisseur>-logs-<env>`, que
`ensure-buckets.sh` crée à côté du bucket des artefacts (un cluster existant le crée à la main). Loki reçoit les clés du store
primaire, sauf si tu exportes **les deux** `OA_LOKI_S3_ACCESS_KEY_ID` et `OA_LOKI_S3_SECRET_ACCESS_KEY` : une paire qui atteint ce
bucket et rien d'autre, créée avec les outils de ton fournisseur (ses clés S3 sont par défaut valables pour tout le compte). Avec les
clés partagées, le bucket séparé protège les sauvegardes d'une erreur de Loki, **pas** d'un Loki compromis, et le script le dit.
Un cluster semé avant ce changement garde une entrée Loki qui pointe sur le bucket des sauvegardes (create-only).

**Les sauvegardes peuvent aussi avoir leurs propres paires.** Exporter **les deux** `OA_BACKUP_S3_ACCESS_KEY_ID` / `OA_BACKUP_S3_SECRET_ACCESS_KEY` (pour `backup/s3-primary`) et, pour le
jumeau `-backup` sur le store du réplica, `OA_BACKUP_REPLICA_S3_ACCESS_KEY_ID` / `OA_BACKUP_REPLICA_S3_SECRET_ACCESS_KEY`, chacune limitée à son bucket (la forme : `backup-policy.fr.md`,
section 4). Sans elles, le cluster détient les clés de l'opérateur, qui ouvrent aussi les buckets d'état, d'artefacts et de journaux, et le script le dit. `scripts/ops/s3-isolation-check.sh <tfvars>`,
avec les mêmes variables exportées, montre qui ouvre quoi. Pour changer une entrée qui existe, `task rotate-secret -- <chemin> --apply` écrit une nouvelle version et relance les ExternalSecrets (`incident-response.fr.md`, section 7).

Les clusters semés avant ce changement gardent ce qu'ils ont (create-only) : si
`backup/s3-replica` porte les clés du primaire pour un réplica chez un autre cloud (#296),
le corriger avec `task rotate-secret -- backup/s3-replica --apply` (ou à la main : `bao_admin kv put -mount=secret backup/s3-replica …`).

`s3-primary` alimente trois mécanismes d'un coup : restic, PITR CNPG et backups de volumes
Longhorn. Tant que ce n'est pas semé, les ExternalSecrets restent NotReady, les CronJobs à
l'arrêt et Loki ne s'installe pas — c'est voulu. Test :
`kubectl create job --from=cronjob/openbao-snapshot test -n foundation-vault`.

## 4. Pré-vol des quotas — avant de déployer

```bash
source .env.sh
task preflight-quotas PROVIDER=outscale -- --add-vms 6 --add-cores 12 --add-ram-gb 22   # exemple management-outscale
```

Sort en erreur si la topologie dépasse. Ça compte : Outscale plafonne à 40 Go de
RAM, un management 3+3 de nœuds `tinav5.c2r7p2` en demande 44 (aucun exemple livré
n'est dans ce cas), et le dépassement est toléré à la création avant que toute VM
suivante ne soit refusée en silence. OVH plafonne à
10 instances — le management (7) plus un seul enfant (2). Cf. `docs/status.md` ;
les options pour chaque exemple livré sont dans [`capacity.fr.md`](capacity.fr.md).

## 5. Planifier le snapshot etcd

Un raccourci de RTO, pas la sauvegarde de référence : Flux reconstruit le contenu
du cluster, ceci couvre ce qui ne vit que dans etcd.

```bash
40 3 * * * <repo>/scripts/ops/etcd-snapshot-cron.sh ovh ~/.ssh/<clé> >> <log> 2>&1
```

Utiliser le wrapper, pas la task directement — les raisons sont dans son en-tête.
Il tourne sur la machine qui détient le dépôt ET les credentials.

## 6. Accès admin aux UIs

Le chemin d'administration atteint la gateway sur une **IP privée du VPC**, par le bastion (son groupe de sécurité est limité à
`admin_ip`). Routes : `vault|grafana|zitadel.openaether.local`, et `longhorn.openaether.local` seulement là où la route Longhorn a été ajoutée à la main (elle n'a
pas d'authentification et n'est pas dans la kustomization par défaut).

⚠️ **Ce chemin privé n'est pas toute l'exposition.** Avec `deploy_app_lb = true`, le load balancer applicatif transmet les ports publics 80/443 vers les NodePorts de la même
Gateway, sans filtre de source : chaque route répond alors à quiconque pose son en-tête Host, et la connexion propre à la route est sa seule protection
(le registre est `OpenAether-apps/docs/public-exposure.md` ; le tableau du filtrage est [`network.fr.md`](network.fr.md), section 6). Désactivé par défaut.

**Filtre de source optionnel, `app_lb_allowed_cidrs`** (une liste de CIDR IPv4, vide = pas de filtre = ce que faisait un cluster avant son existence ; chez Outscale c'est une règle `0.0.0.0/0` explicite sur 80 et 443, car un groupe de sécurité n'admet rien de ce qui n'est pas listé : jusqu'à la 0.4.0-rc1, le load balancer Outscale était fermé à tous quand la liste était vide, labo 27 partie C). Renseignez-la dans les tfvars et lancez le `tofu plan` habituel :
le plan doit montrer une **mise à jour en place** des frontaux Scaleway / listeners OVH (ou de nouvelles règles Outscale) et aucun `must be replaced` : un load balancer remplacé change l'IP publique.
La liste doit contenir tous les clients publics à conserver (un bureau, un runner CI, une sonde de disponibilité) ; l'adresse de sortie du cluster est ajoutée pour vous, car les pods joignent
`https://zitadel.openaether.local` par le load balancer. Déployez par étapes : vide, puis `["0.0.0.0/0"]` (mécanisme actif, encore ouvert : le plan montre la mise à jour en place),
puis vos CIDR sur UN provider, vérification, puis les autres. Le retour arrière est la liste vide. Non exécuté sur un cloud : les contrôles sont dans la checklist de laboratoire ; il filtre des adresses et n'authentifie rien.

```bash
# HTTPS (après l'étape 2)
ssh -i <clé bastion> -L 8443:<IP gateway>:443 bastion@<IP bastion> -N
# /etc/hosts : 127.0.0.1 grafana.openaether.local zitadel… vault…
```

⚠️ **Ce forward est refusé par le bastion tel que livré** : son `PermitOpen` liste 6443 et 50000 (et 8200 sur l'egress historique), pas 443 ; ssh répond
`administratively prohibited`. Le dépôt n'a volontairement aucun interrupteur pour des ports supplémentaires. **La voie supportée pour tout autre port du cluster** est `kubectl port-forward` par le
tunnel de l'API existant (6443, kubeconfig comme pour tout `kubectl`) : `kubectl --kubeconfig $KC -n <namespace> port-forward svc/<service> <port local>:<port du service>`,
puis `127.0.0.1:<port local>` dans le navigateur. Élargir `PermitOpen` reste une décision à prendre et à documenter (`hardening.fr.md`, section 2).
Non exécuté sur un cloud : à vérifier sur le premier cluster. Ce que le dépôt script par le même tunnel :
`./scripts/ops/local-admin-portforward.sh` (kubectl port-forward vers OpenBao, Flux et Grafana sur 127.0.0.1, sans TLS ni routage par Host).
Si vous ouvrez 443, importer la root CA dans le navigateur.

**Il n'y a pas de root token OpenBao à utiliser au quotidien** : il est révoqué à l'amorçage, et un jeton de secours demande un quorum de porteurs de parts de
récupération (apps `vault/README.md`). Une personne nommée travaille par une identité de ServiceAccount, échangée dans le pod contre un jeton qui dure quelques heures : `bao_admin`
ci-dessus est `openaether-admin` ; l'identité en lecture seule est le même assistant avec le ServiceAccount et le rôle `openaether-reader` :

```bash
bao_reader() {
  kubectl --kubeconfig $KC -n foundation-vault create token openaether-reader --duration=15m \
  | kubectl --kubeconfig $KC -n foundation-vault exec -i openbao-0 -- sh -c \
      'BAO_TOKEN="$(bao write -field=token auth/kubernetes/login role=openaether-reader jwt=-)" exec bao "$@"' sh "$@"
}
```

`openaether-admin` couvre l'exploitation courante mais refuse explicitement sceller, rekey, rotation de clé, émission de jetons et écriture de politiques, de montages ou de rôles — cela reste au
quorum des parts de récupération (ou à git, pour la configuration), délibéré et rare. Les chemins d'administration et qui les détient : [`security-architecture.fr.md`](security-architecture.fr.md).

⚠️ Si ton IP publique change, le bastion ne te laisse plus entrer, et un simple `task infra-apply` s'arrête
à son contrôle des tunnels : ils ne peuvent pas être reconstruits avant que l'apply passe. Mettre la nouvelle
adresse dans `admin_ip` et le lancer sans le contrôle et sans la lecture de santé :
`OA_SKIP_TUNNEL_GUARD=1 TF_VAR_skip_health_check=true task infra-apply PROVIDER=… APPROVE=auto`. Mesuré sur
Scaleway, le 2026-10-04 : le groupe de sécurité du bastion et l'ACL du load balancer ont été mis à jour, l'apply
a pris moins de quatre minutes, SSH vers le bastion remarchait et `cluster-verify` a passé 13/13. `admin_ip`
refuse désormais une liste vide, une adresse sans préfixe et un `/0` — c'est la liste d'autorisation devant sshd
du bastion ET devant 6443.

**Le bastion reste, durci sur place (décision, #82, 2026-10-03).** Un émetteur OIDC
pour l'apiserver, une CA SSH ou un plan de contrôle WireGuard demanderaient chacun un
hôte toujours allumé hors de tout cluster. OpenAether n'a aujourd'hui qu'un opérateur,
et aucune restauration éprouvée de bout en bout sur un cloud réel (#57) : cet hôte
serait une chose de plus à garder en vie pour rien. Les quatre `bastion.tf` et
`admin_ip` restent dans le contrat provider. À rouvrir avec deux opérateurs ou plus,
ou un service à état dont la restauration a été jouée. (Des options pour plusieurs opérateurs, une AC SSH que le bastion
approuve et une sortie Internet fermée sont venues après ; aucune n'opère une AC ni ne rend le bastion éphémère.)

⚠️ **Le kubeconfig n'est pas révocable.** `talosctl kubeconfig` émet un
certificat client pour `O=system:masters`, qui court-circuite RBAC, et
Kubernetes ne sait pas révoquer un certificat client : un kubeconfig qui fuite
reste valable jusqu'à son expiration, et le seul remède est de faire tourner la
CA du cluster. Il expire par défaut 365 jours et 10 s après son émission ; une clé de configuration machine de Talos,
`cluster.adminKubeconfig.certLifetime`, pourrait le raccourcir, mais ce dépôt ne la définit pas et
si le kubeconfig du provider la suit n'a pas été essayé (`key-management.fr.md`, K2) ; lire la date du vôtre avec
`kubectl config view --raw -o jsonpath='{.users[0].user.client-certificate-data}' | base64 -d | openssl x509 -noout -enddate`. Traiter ce fichier comme le secret qu'il est — il est aussi dans
le tfstate et dans les deux stores d'artefacts. Pour le travail en lecture
seule, porter moins : `task talosconfig-new PROVIDER=…` émet un talosconfig
`os:reader` qui expire en heures et ne peut pas s'en forger un d'admin (prouvé
par `task local-rbac`). Aussi joué à travers les tunnels sur un vrai cluster OVH
(2026-10-03) : `TALOSCONFIG=<ce fichier> task cluster-verify PROVIDER=…` passe 13/13
avec lui, alors que `talosctl get machineconfig` est refusé. En émettre un et le
réutiliser jusqu'à son expiration plutôt qu'un par exécution : émettre est une
écriture sur l'API Talos, et une lecture ne devrait pas en demander.


**Garde de l'accès de secours (décision du propriétaire, 2026-11-17 ; #331).** Le kubeconfig et le talosconfig admin sont gardés en copies chiffrées gpg dans
les deux stores d'artefacts (`task restore-artifacts … --from replica` lit la copie de l'autre fournisseur). Ce qui les ouvre est la phrase de passe
des artefacts (`TF_VAR_artifact_passphrase`, K6), et sa garde dépend du mode :
- **Lab :** l'assistant exécute tout ; la phrase de passe est dans le gestionnaire de mots de passe du propriétaire (perso ou pro selon l'usage).
- **Production :** le propriétaire, ou un autre opérateur nommé, lance les commandes et stocke les clés, la phrase de passe allant dans le gestionnaire de cette personne.
- **Détenteur et rotation :** un seul détenteur aujourd'hui (le propriétaire). Réémettre le kubeconfig chaque année (`task kubeconfig`), avant les 365 jours ; ajouter un second détenteur quand un second opérateur existe.

**Identités nommées et de courte durée (`task kubeconfig-new`).** Pour le travail courant, ne pas porter le fichier partagé : tunnels ouverts,
`task kubeconfig-new PROVIDER=… NAME=alice` dépose une CertificateSigningRequest (signataire `kubernetes.io/kube-apiserver-client`,
`expirationSeconds`, 8 h par défaut, de 10 min à 24 h acceptés) pour `CN=alice`, `O=oa:readers`, et écrit un kubeconfig en 0600 hors du dépôt
(`~/.kube/oa-alice-reader.kubeconfig` ; un chemin dans le dépôt est refusé). `ACCESS=admin` demande `O=oa:admins` (cluster-admin via le
groupe). La clé privée est générée sur votre machine ; le fichier `system:masters` ne sert qu'à déposer et approuver la demande, et reste le
credential de secours sous séquestre, pas le routinier. Qui détient ce credential et quand il est ré-émis est dans le paragraphe sur la garde de l'accès de secours ci-dessus (infra #331, décidé : un détenteur aujourd'hui) ; la limite est dans [`support.fr.md`](support.fr.md). Ce que chaque groupe peut faire est dans la brique apps `platform-rbac` (`oa-admins` vers `cluster-admin`,
`oa-readers` vers `view`) : un certificat portant un groupe qu'aucun binding ne nomme ne peut rien faire. `rbac-review` et `cluster-security` 3.7 autorisent exactement ces deux bindings et rien d'autre sous ces noms.

- **Le fichier partagé sert au premier administrateur.** Un porteur de `oa:admins` renouvelle son certificat, et en émet pour les autres, depuis son
  propre kubeconfig, sans l'état ni l'accès de secours : `KUBECONFIG=~/.kube/oa-alice-admin.kubeconfig scripts/ops/kubeconfig-new.sh alice --role admin`
  (puis `bob` pour quelqu'un d'autre). Un lecteur ne peut pas renouveler : un administrateur le fait. Personne ne peut demander `system:masters`, l'API le refuse.
- **Couper quelqu'un avant l'expiration du certificat**, c'est supprimer le binding de son **groupe**, ce qui coupe tous les porteurs d'un coup : un
  binding de groupe ne peut pas viser une seule personne. Flux remet le binding, donc d'abord `flux suspend kustomization platform-rbac` (ou un patch de
  `spec.suspend`), puis le supprimer, et attendre l'expiration de ce certificat (24 h au plus) avant de reprendre ; d'ici là les autres passent par l'accès
  de secours. Un administrateur a pu émettre d'autres accès : lire le journal d'audit.
- **Exercice :** `task identity-drill PROVIDER=…` émet un lecteur et un administrateur pour 10 minutes et vérifie tout cela sur le cluster (`CUT=1` : le
  binding supprimé puis remis ; `EXPIRY=1` : attend le refus). Joué sur un Kubernetes 1.37 local (kind) et sur Scaleway (2026-12-27, une fois : 16 sur 16, refus après 602 s).

Cela n'ajoute ni OIDC (prévu en 1.0.0, avec un émetteur que vous apportez) ni MFA. Le journal d'audit de l'apiserver nomme la personne.

**Revue à chaque changement de personnel.** Quand quelqu'un arrive ou part, lancer `task rbac-review` (un `kubectl` en
lecture seule, `KUBECONFIG` posé) : il liste chaque binding et ses sujets dans `rbac-review/rbac-review-<date>.tsv` et signale
un User/Group nommé, un binding anonyme et un `cluster-admin` hors liste d'autorisation (celle de `cluster-security-tests.sh`
3.7). Là où la brique apps `platform-rbac` est réconciliée, les deux bindings ci-dessus ne sont pas signalés ; la réponse attendue est
sinon « rien de signalé », donc une ligne signalée est une décision à consigner ou un binding à supprimer. Révoquer le certificat partagé reste faire tourner la CA ; la
revue ne fait que trouver ce qui d'autre donne accès.
Côté réseau, `task cluster-exposure PROVIDER=…` sonde les adresses publiques (à lancer une fois depuis une adresse absente de
`admin_ip` avec `FROM=denied` : 22 et 6443 doivent alors être fermés) et `task cluster-netcheck PROVIDER=…` envoie du trafic que
les politiques doivent rejeter. `task cluster-security` accepte `ENVIRONMENT=prod` pour échouer sur un Secret `openbao-recovery-dev`.

### Socle OS du bastion (optionnel, `bastion_baseline`)

Désactivé par défaut : le cloud-init est identique à l'octet à celui de 0.1.0. Pour l'activer, dans le tfvars :

```hcl
bastion_baseline = { enabled = true }   # + audit_logging (défaut true), restrict_ssh_source, time_servers, revoked_keys
```

⚠️ **Cela change le `user_data` du bastion, ce qui remplace la VM sur OVH et Outscale** (nouvelle IP publique, nouvelle clé
d'hôte, les tunnels Talos tombent avec) et sur Scaleway et Proxmox le plan tranche (cloud-init ne tourne qu'au premier démarrage : une VM en marche garde l'ancien jusqu'à
sa recréation) : le lire. L'appliquer sur un cluster neuf ou
dans une fenêtre prévue, jamais pendant un bootstrap ou une montée de version, avec une seconde session ou la console du
provider ouverte. Lire le plan : le bastion doit être la seule chose remplacée.

Ce qu'il ajoute, chaque point nommé par l'exigence ANSSI qu'il adresse (BP-028 est le guide GNU/Linux, NT-007 celui de SSH,
NT-006 celui du filtrage ; rien ici ne revendique la conformité) : sysctl (R9, R11, R12 sans les options ARP, R14), auditd avec
des règles execve, `/etc`, mount, modules et ptrace et sans `-e 2` (R73), un journald persistant plafonné à 200 Mo / 90 jours,
`LogLevel VERBOSE` et un second fichier sshd avec les directives que demandent NT-007 R14/R15/R23, `authorized_keys.d`
appartenant à root (R50), `/var/tmp` noexec (R28), `/boot` en 700 (R29), umask 0077 (R36), sudo réservé à son groupe et l'utilisateur du bastion hors de ce groupe (R38), ni
tcpdump ni netcat (R58, nouvelles VM seulement), et dans le nftables de la VM : les rejets journalisés et l'ICMP limité à
echo-request et fragmentation-needed (NT-006 R3/R6). `restrict_ssh_source = true` limite aussi le port 22 à `admin_ip` dans la VM
(Proxmox n'a pas de security group), mais `admin_ip` entre alors dans le user_data : le changer remplace le bastion, et un
bastion en marche garde l'ancienne liste - à laisser désactivé là où ce n'est pas acceptable. Le port 22 reste 22 : le security
group du cloud est la vraie liste d'autorisation, et les tunnels (`talos-tunnels.sh`) comme ce guide l'utilisent ; la clé,
l'utilisateur et les redirections `PermitOpen` ne bougent pas.

`time_servers` remplace le service de temps de l'image par chrony sur ces serveurs. `revoked_keys` est **la procédure de
départ** : retirer la clé de `bastion_ssh_keys` ET la lister ici, pour qu'elle soit refusée même sur un bastion non reconstruit.
Changer l'un ou l'autre remplace le bastion, comme ci-dessus. Associer chaque clé à une personne dans un fichier tenu à côté du
tfvars (`ssh-keygen -lf <clé>.pub` donne l'empreinte que porte la ligne de connexion `Accepted publickey ... SHA256:<empreinte>`).

Les journaux meurent avec la VM : `scripts/ops/bastion-logs-pull.sh <ip> bastion <clé>` copie le journal (ssh, sudo, rejets nft ;
incrémental) et le journal d'audit hors de la VM (avec `audit_logging = false` il n'y a pas de journal d'audit : seul le journal est exporté et le script dit que la partie audit a été sautée ; un compte qui ne peut pas lire le journal est refusé avec la raison), chiffrés si `OA_LOGS_PASSPHRASE` est posée, et avec `OA_LOGS_UPLOAD=1` déposés dans le bucket d'artefacts des deux stockages objet
(section suivante). Les pistes d'audit côté cloud et le syslog d'un hôte Proxmox sont à part et rien ici ne les exporte.

Vérifier un bastion déployé avec `BASTION_BASELINE=1 scripts/ops/bastion-harden-check.sh <ip> bastion <clé> [<ip d'un control plane>]` ; ajouter
`BASTION_AUDIT=0` quand le bastion a `audit_logging = false` (imposé par la sortie fermée) : auditd n'est alors pas vérifié, puisqu'il n'est pas
installé, mais le journal persistant, les groupes `adm` / `systemd-journal` et la ligne d'empreinte de connexion le restent (aucun paquet requis).
Avant
de dépenser quoi que ce soit, `task bastion-baseline-check` exécute les fichiers rendus sur Ubuntu 22.04 et 24.04 dans Docker
(une vraie connexion sshd, les tunnels via `PermitOpen`, les clés révoquées, les règles de pare-feu chargées, les noms sysctl,
la syntaxe des règles d'audit).

### Identité, clé d'hôte et sortie Internet du bastion (optionnel)

Quatre options indépendantes, toutes désactivées par défaut : un cluster qui n'en règle aucune garde le cloud-init identique à
l'octet (empreinte épinglée dans `test-cluster-checks.sh`). Barreau atteint : mocké (`task test`, les harnais à stubs) et Docker
local (`task bastion-identity-check` : un vrai sshd et un vrai nftables sur Ubuntu 22.04 et 24.04). **Rien de tout cela n'a encore
tourné sur une image cloud.** Comme le socle, chaque option qui change `user_data` remplace le bastion sur OVH et Outscale
(nouvelle clé d'hôte) et est ignorée par une instance en marche ailleurs : appliquer dans une fenêtre prévue, jamais pendant un
bootstrap ou une montée de version. Sur Proxmox elles ne touchent que la VM bastion (`enable_bastion = true`) ; le chemin par défaut
(l'hôte sert de bastion) n'est pas touché.

**Opérateurs nommés (`bastion_admins`).** `bastion_ssh_keys` et le compte partagé `bastion` restent : c'est le chemin
d'automatisation et de secours (CI, `auto_tunnels`, la clé de `bootstrap-phase2`). Chaque entrée ci-dessous est un compte unix de
plus dans `bastion-admins` (pas de sudo, pas de mot de passe, son propre `/etc/ssh/authorized_keys.d/<nom>`), si bien que la ligne de
connexion de sshd nomme une personne :

```hcl
bastion_admins = {
  alice = { ssh_keys = ["sk-ssh-ed25519@openssh.com AAAA… alice-token"] }
  dave  = { ssh_keys = [] }          # uniquement par certificat : demande bastion_ssh_ca_public_key
}
bastion_require_hardware_key = true  # toute clé de bastion_admins doit être sk-* ; bastion_ssh_keys n'est PAS vérifiée
```

Se connecter en tant que personne : `SSH_USER=alice task tunnels-up PROVIDER=… KEY=…` (`talos-tunnels.sh` lit `SSH_USER` ; le
`bastion_user` de l'état reste le compte partagé, que les tunnels du single-apply gardent aussi). `bastion_require_hardware_key`
est une vérification au plan seulement : elle ne peut pas rendre le compte partagé adossé à un matériel (une clé de CI ne touche
pas un jeton), donc restreindre qui détient cette clé. Pour un PIN à chaque usage, générer la clé avec
`ssh-keygen -O verify-required` et mettre l'option `verify-required` devant la ligne de clé (la validation accepte un préfixe
d'options) ; aucun jeton FIDO n'était disponible pour le tester. `scripts/ops/bastion-fingerprints.sh` affiche
`compte / empreinte / type / commentaire` pour chaque clé de l'état (`tofu output bastion_access_keys`) : `--find SHA256:…` répond à
« à qui est la clé de cette connexion ». Principals SSH-CA : un certificat d'opérateur nommé doit porter **le nom du compte** comme
seul principal, donc il ne sert pas à se faire passer pour une autre personne (prouvé sur un vrai sshd).

**Départ d'une personne.** `user_data` n'est lu qu'au premier démarrage : retirer quelqu'un du tfvars ne change rien sur un bastion
en marche. Par ordre de préférence :

1. **Certificats de courte durée.** Poser `bastion_ssh_ca_public_key` (le `.pub` de l'AC, une ligne) et ne donner aucune clé aux
   opérateurs (`ssh_keys = []`). Signer pour une journée de travail :
   `ssh-keygen -s <ca> -I alice-$(date +%F) -n alice -V +8h -O permit-port-forwarding alice.pub` (garder `permit-port-forwarding` :
   sans lui la connexion marche et tout tunnel `-L` est refusé). Le départ, c'est *ne plus signer* ; l'accès s'arrête en 8 heures
   au plus et aucun bastion ne change. La clé privée de l'AC devient le joyau : la garder hors ligne ou dans le moteur SSH
   d'OpenBao avec le même TTL maximal de 8 h. Rien ici n'opère l'AC.
2. **Remplacer le bastion** (`tofu apply -replace=<adresse>`, voir le paragraphe sur les correctifs) avec la personne retirée de
   la table et, avec `bastion_baseline`, sa clé listée dans `revoked_keys`. Mesuré : une clé de `revoked_keys` est refusée ET tout
   certificat émis pour cette clé l'est aussi ; révoquer une personne laisse les autres entrer.
3. Une clé d'opérateur compromise, c'est le cas 2 plus un regard sur la sortie de `bastion-logs-pull.sh` pour savoir ce qu'elle a fait.

L'exercice joué hors ligne (`task bastion-identity-check`) : une clé de `revoked_keys` est refusée pendant que les autres opérateurs
entrent encore, et un certificat de 8 h expiré (`-V -2h:-1h`) est refusé. Sur un vrai bastion il n'a pas été joué.

**Clé d'hôte du bastion (`OA_BASTION_PIN_HOSTKEY`).** La clé d'hôte naît sur la VM : on ne peut pas la connaître avant le premier
contact. Les clés d'hôte privées ne sont volontairement **pas** injectées par cloud-init (elles se retrouveraient dans l'état et le
user_data). Ce que les scripts peuvent faire : garder la clé une fois vue et refuser toute autre :

```bash
OA_BASTION_PIN_HOSTKEY=1      task tunnels-up PROVIDER=… KEY=…   # premier contact accepté UNE fois, empreinte affichée ; ensuite strict
OA_BASTION_PIN_HOSTKEY=verify OA_BASTION_HOSTKEY_FP=SHA256:… task tunnels-up …       # un premier contact est refusé si cette empreinte ne correspond pas
```

Lire l'empreinte hors bande : cloud-init affiche les clés d'hôte de la nouvelle VM (un bloc
`-----BEGIN SSH HOST KEY FINGERPRINTS-----`) sur la console de l'instance, que le provider montre comme journal de console ou série
quand il en a un (savoir si chacun des quatre le fait, et à quel moment du démarrage, est une vérification de labo). La clé est gardée
dans `.talos-bastion-known-hosts` (ignoré par git), une entrée par adresse de bastion, écrite seulement après une connexion
réussie, donc une fois cloud-init terminé. Un bastion remplacé qui **réutilise son adresse publique** (le cas courant : l'IP est
sa propre ressource) présente une nouvelle clé et est **refusé** ; une fois la nouvelle empreinte vérifiée,
`OA_BASTION_FORGET=1 OA_BASTION_HOSTKEY_FP=SHA256:… task tunnels-up …` l'épingle de nouveau. Sans la variable rien ne change : le
fichier est vidé à chaque lancement et la première clé acceptée, comme avant. `bastion-harden-check.sh` et `bastion-logs-pull.sh`
ne prennent plus une clé à l'aveugle non plus (le contrôle utilisait `StrictHostKeyChecking=no`) : ils utilisent le fichier épinglé
quand il contient le bastion, sinon affichent l'empreinte, et `OA_BASTION_HOSTKEY_FP` fait échouer le contrôle sur une différence.
Un *certificat* d'hôte de l'AC SSH supprimerait l'étape du premier contact ; il n'est pas fait.

**Fermer la sortie Internet (`bastion_internet_egress`).** Le nftables et le security group du bastion laissent passer 80/443
vers n'importe quelle adresse (`unattended-upgrades` en avait besoin). Pour l'activer :

```hcl
bastion_internet_egress = {
  mode        = "closed"
  dns_servers = ["<IP du résolveur du provider>"]   # optionnel : DNS vers elles seules ; vide = DNS ouvert vers toute adresse
  ntp_servers = ["<IP du serveur NTP>"]             # optionnel, adresses seulement : une source chrony par NOM donne des adresses que ceci ne peut pas lister
}
```

Fermé veut dire : plus de 80/443 dans le pare-feu de la VM ni dans le security group (Scaleway, OVH, Outscale), la règle vers le
cluster se réduit à TCP 6443 et 50000 sur le vrai sous-réseau du cluster (Scaleway : le sous-réseau réellement utilisé par le
réseau privé, pas tout le 172.16.0.0/12 ; OVH : le CIDR de la ressource sous-réseau, pas un littéral ; Outscale : le Net), l'ICMP
seulement dans ce sous-réseau, **8200 disparaît** du pare-feu et de `PermitOpen` (rien dans ce dépôt ni dans OpenAether-apps ne
redirige 8200 par le bastion ; OpenBao s'atteint avec `bao_admin` et des port-forward), les adresses du service de métadonnées
restent joignables sur le port 80 (cloud-init et les agents du provider en ont besoin), et `curl`, `netcat`, `tcpdump`,
`unattended-upgrades` ne sont ni installés ni activés. Le premier démarrage n'est pas touché : les paquets sont installés avant
l'activation du pare-feu. Le bastion Proxmox n'a pas de security group : seules les règles dans la VM s'y appliquent.

**C'est le compromis : un bastion fermé ne se met pas à jour sur place.** On le corrige en le remplaçant, à échéance ou sur avis de
sécurité : fermer les tunnels (`scripts/bootstrap/talos-tunnels.sh close`), puis `TF_VAR_skip_health_check=true tofu apply -replace=<adresse>` (le contrôle de santé a besoin des tunnels qu'on vient de fermer et échoue après ses 15 minutes, vu sur OVH le 2026-10-17 ; le remplacement lui-même a pris moins d'une minute) avec l'adresse de la
ressource d'instance `…bastion` du module provider (`module.scw[0].scaleway_instance_server.bastion`,
`module.ovh[0].openstack_compute_instance_v2.bastion`, `module.outscale[0].outscale_vm.bastion`,
`module.proxmox[0].proxmox_virtual_environment_vm.bastion[0]`), jamais pendant un bootstrap ou une montée de version (les tunnels
tombent avec). Un remplacement est aussi le seul moyen de passer le bastion sur une nouvelle image : les ressources ignorent un
changement d'image, donc un nouveau défaut (Ubuntu 24.04 depuis la 0.5.1) n'atteint que les nouveaux bastions. L'IP publique est sa propre ressource et survit ; la clé d'hôte non (voir plus haut). Sur Outscale, le `outscale_public_ip_link` ne revient pas toujours dans la même exécution (vu au lab 11, infra #360 : le nouveau bastion était injoignable jusqu'à un second apply) : terminer tout `-replace` du bastion par un simple `tofu plan`, qui doit répondre `No changes` ; s'il montre le lien à créer, refaire un `tofu apply` avant `tunnels-up`. L'association d'IP flottante d'OVH et l'équivalent Scaleway n'ont pas été vérifiés pour le même défaut. Une chaîne d'image préparée puis
remplacée ou un hôte de rebond éphémère ne sont pas construits. Pour rouvrir la sortie le temps d'une fenêtre, remettre le mode à
`legacy` et remplacer le bastion. `BASTION_EGRESS=closed scripts/ops/bastion-harden-check.sh …` vérifie le résultat (80, 443, une
autre adresse publique et 8200 refusés, outils absents, minuteurs de mise à jour éteints) ; sans la variable le contrôle attend l'état
legacy, où 80/443 sont ouverts par construction (il attendait le port 80 bloqué, ce que les règles livrées n'ont jamais fait).

**Le premier démarrage ne peut pas installer de paquet :** le groupe de sécurité est fermé dès la création du bastion, aucun miroir n'est
joignable. C'est pourquoi `closed` avec `bastion_baseline` est refusé au plan, sauf `audit_logging = false` et `time_servers` vide (auditd et
chrony ne seraient jamais installés ; un vrai run OVH a fini avec cloud-init en erreur et sans auditd). `curl`, `wget` (livré par l'image), `netcat` et `tcpdump` sont
purgés hors ligne ; les avoir fermé suppose une image qui embarque déjà ce qu'il faut.

**Journaux hors de la VM et qui se cache derrière une connexion.** `scripts/ops/bastion-logs-pull.sh <ip> <utilisateur> <clé>` tire le
journal (ssh, sudo, rejets nft) et le journal d'audit, chiffrés avec `OA_LOGS_PASSPHRASE`. Avec `OA_LOGS_UPLOAD=1` il les dépose aussi
dans le bucket d'artefacts des deux stockages objet sous `backups/bastion-logs/`, le curseur du journal servant de filigrane gardé
là aussi (un tirage depuis une autre machine reprend où le dernier s'est arrêté ; un stockage en panne est ré-essayé, pas sauté).
Le lancer par cron ou CI, chaque jour ; entre deux tirages les journaux vivent sur la VM et ne sont pas inviolables. Relire un
fichier : `gpg -d journal-<ts>.export.gpg | systemd-journal-remote -o r.journal -` puis `journalctl --file r.journal` (vérifié sur un
export fabriqué à la main ; le premier vrai est une étape de labo). Garder la sortie de `scripts/ops/bastion-fingerprints.sh` avec les
journaux : la ligne de connexion porte l'empreinte de la clé, la table dit à qui elle est. Les pistes d'audit côté cloud (Scaleway
Audit Trail, OVH Activity logs, journaux d'API d'Outscale) et le syslog d'un hôte Proxmox ne sont exportés par rien ici : tant que
personne n'en est responsable, les exporter à la main pour la durée de conservation voulue et les ranger chiffrés à côté des journaux
du bastion ; qui peut modifier l'IAM et les security groups fait partie de la même question.


## 7. SSO Grafana via Zitadel (OIDC)

Une fois par cluster, côté Zitadel : une application **Web**, méthode **Code** +
PKCE, redirect `https://grafana.openaether.local/login/generic_oauth`, un rôle
projet `grafana-admin`, et « User Info inside ID Token » activé. Puis :

```bash
bao kv put secret/grafana/oidc client-id=… client-secret=…
```

⚠️ Le scope de rôles `urn:zitadel:iam:org:projects:roles` est **indispensable** —
sans lui Zitadel n'émet aucun claim de rôles et tout le monde retombe sur
`Viewer`. Mesuré, et déjà posé dans `apps/base/observability/grafana.yaml`.

Grafana démarre même non semé (les variables OIDC sont `optional`) : seul le
bouton Zitadel est inopérant. Le formulaire local reste actif comme filet — ne le
désactiver qu'une fois le SSO éprouvé.

## 8. Tests navigateur

Tout le reste se vérifie en ligne de commande. Ces trois points non : ils
reposent sur des redirections et des cookies. **Prérequis bloquant : l'étape 2** —
tant que l'intermediate n'est pas signé, le listener HTTPS reste
`Programmed=False`. Vérifier avec :

```bash
kubectl get gateway -n services-gateway openaether-gateway \
  -o jsonpath='{range .status.listeners[*]}{.name}={.conditions[?(@.type=="Programmed")].status}{"\n"}{end}'
```

1. **SSO Grafana** — le seul point vraiment ouvert. Le bouton doit apparaître, la
   connexion aboutir, et un compte porteur de `grafana-admin` ressortir en
   **Admin**. Si tout le monde reste `Viewer`, Zitadel émet la forme préfixée par
   l'ID de projet : décoder le token
   (`curl -H "Authorization: Bearer <token>" …/oidc/v1/userinfo | jq 'keys'`) et
   reporter cet ID dans `role_attribute_path`. La *structure* du claim, elle, est
   confirmée.
2. **UI OpenBao** derrière la gateway — valide `credentialName`, donc que la
   gateway parle en TLS **vérifié** à OpenBao. Un 503 avec `client sent an HTTP
   request to an HTTPS server` signifie que le DestinationRule n'est pas pris en
   compte.
3. **Ingress public hors tunnel** — `curl -kv --resolve
   grafana.openaether.local:443:<IP app-LB> https://grafana.openaether.local/login`,
   qui confirme le chemin LB → nodePorts 30080/30443 de bout en bout.

## 9. Enfants CAPI (si la surcouche est piochée)

Avant d'activer un fichier dans `apps/clusters/`, poser les secrets **hors git** :

```bash
kubectl create secret generic scaleway-capi-credentials -n capi-clusters \
  --from-literal=SCW_ACCESS_KEY=… --from-literal=SCW_SECRET_KEY=…
kubectl create secret generic <enfant>-substitutes -n flux-system \
  --from-literal=SCW_PROJECT_ID=…
# kubeconfig de l'enfant, généré par CAPI :
kubectl get secret <enfant>-kubeconfig -n capi-clusters \
  -o jsonpath='{.data.value}' | base64 -d > <enfant>.kubeconfig
```

⚠️ **Ne jamais modifier les values Cilium d'un enfant vivant.** L'upgrade Helm
fait rouler le CNI sur un cluster à 2 nœuds sans marge ; le 2026-07-26 les deux
edges en sont sortis dégradés. Recréer l'enfant (`task edge-down`, puis
réactiver son fichier) est plus rapide et plus sûr. Les bonnes valeurs sont déjà
dans `apps/clusters/*.yaml` et `task apps-validate` contrôle cet alignement.

*Une exception a été mesurée, une fois (OpenAether-apps 0.4.5, Scaleway, un enfant vivant à 2 nœuds, 1 plan de contrôle + 1 worker, n=1) :* un changement de values limité à la stratégie de mise à jour (`updateStrategy.rollingUpdate.maxUnavailable: 1` sur le DaemonSet des agents et sous `envoy.updateStrategy`) a traversé l'upgrade Helm sans redémarrer aucun pod, et l'API de l'enfant a continué de répondre. Les DaemonSets vivants portaient déjà une annotation `kubectl.kubernetes.io/restartedAt` issue d'un redémarrage manuel antérieur ; la variante sans elle, et un autre fournisseur, n'ont pas été jouées. **Un changement qui modifie le modèle de pod ou la ConfigMap n'a PAS été testé** : il ferait rouler les agents (un à la fois depuis la 0.4.5, donc une mise à jour deux fois plus longue), et la dégradation du 2026-07-26 n'est pas connue pour avoir été limitée à la stratégie. La règle ci-dessus tient pour lui.

Un enfant sain sur le profil `workload` affiche **19/19 Kustomizations**. Ce
compte bouge à chaque brique ajoutée au DAG — le vérifier avec
`python3 scripts/pick.py vault eso certs gateway`, ne pas lire un changement
comme une régression. Le compte du cluster de management lui-même (35 sur le labo mesuré au § 3)
est au § 3 ; aucun des deux nombres n'est une constante.

## Checklist

- [ ] Clé de seal OpenBao + parts de recovery escrowées pour deux dépositaires, prouvées et attestées (`task escrow`)
- [ ] Password restic escrowé (la même commande)
- [ ] Intermediate signé (HTTPS opérationnel)
- [ ] Buckets créés + destinations semées
- [ ] Premier snapshot testé sur les 2 destinations
- [ ] Root CA importée, tunnel testé
- [ ] (CAPI) secrets enfants posés, kubeconfig extrait
