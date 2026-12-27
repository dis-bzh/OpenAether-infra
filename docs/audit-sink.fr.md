# Puits d'audit — une seconde copie des journaux d'audit et de sécurité, hors du cluster

🇬🇧 [English version](audit-sink.md)

> Conception pour infra #318. **Statut : conçu, testé hors ligne, et exécuté une fois sur un vrai cluster (laboratoire 23 : cluster Scaleway de 3 plans de
> contrôle et 5 workers, puits chez OVH, verrou GOVERNANCE) : les résultats, y compris ce qui a échoué, sont à la section 10.** Ce seul couple, une
> journée d'un laboratoire, un seul mode de verrou. Les critères de réussite du laboratoire sont à la section 9. Aucune conformité à un document de
> l'ANSSI n'est revendiquée.

## 1. Pourquoi, et la classe des données

Le journal d'audit Kubernetes, les journaux des nœuds et les journaux de flux réseau vivent dans le cluster qu'ils décrivent : un
attaquant cluster-admin (ou un cluster perdu) les emporte avec lui. La décision du mainteneur du 2026-10-22 place les **journaux
d'audit et de sécurité en classe A : zéro perte**. Les métriques et journaux ordinaires restent en **classe B** (perte bornée,
inchangée : Loki et VictoriaMetrics comme avant).

Classe A signifie ici : le flux est copié, **avant que quoi que ce soit soit supprimé à la source**, vers du stockage objet **hors du
cluster**, avec un verrou d'objet et un chiffrement côté client, et une vérification dit quand la copie cesse d'arriver. C'est
optionnel : avec `audit_sink_placement = "off"` (le défaut), rien ne change dans ce dépôt ni dans les apps.

Périmètre aujourd'hui : le **journal d'audit de l'API Kubernetes** des control planes (le composant optionnel `audit-log-sink` des
apps, à côté de `audit-log-collector`). Les journaux des nœuds (services Talos et noyau) et les journaux de flux Cilium **ne sont pas
encore expédiés par ce composant** ; la section 8 dit pourquoi et ce qui manque. Les journaux du bastion vont déjà vers les deux
magasins de sauvegarde (`bastion-logs-pull.sh`).

## 2. Où vit le puits : un choix, avec ses garanties

`audit_sink_placement` dans le tfvars. La **proposition** par défaut quand on active le puits est `other_provider`.

| Choix | Le puits est | Survit à | Ne survit pas à | Coût et effort |
|---|---|---|---|---|
| `other_provider` (proposé) | chez un autre cloud que le cluster (cluster Scaleway : OVH ; même appariement que le magasin réplique des sauvegardes) | perte d'un site ou d'une région, panne d'un fournisseur, **un événement sur le compte du cloud du cluster** (suspension, identifiants volés, incident du plan de contrôle) | un événement sur le compte du puits lui-même ; une paire de clés du puits volée peut ajouter des objets (pas retirer les verrouillés) | un second compte cloud et ses clés ; sortie vers un autre fournisseur |
| `same_provider_other_region` | chez le même fournisseur, dans une autre région | perte d'un site ou d'une région | **un événement au niveau du compte atteint les deux copies**, sauf si le verrou est `COMPLIANCE`, que même le propriétaire du compte ne peut pas lever avant son terme | moins cher, un seul compte à protéger, rien de nouveau à apprendre |
| `both` | sur les deux ci-dessus, deux copies indépendantes | l'union | la perte simultanée des deux comptes | deux expéditeurs, stockage doublé |

Règles appliquées par l'outillage (`scripts/lib/audit-sink.sh`, lu par `ensure-buckets.sh`, `seed-openbao.sh` et
`backup-key-recipe.sh`, et par un bloc `check` de la racine du cluster) :

- `other_provider` : le point d'accès du puits ne doit pas être chez le fournisseur du cluster ; refusé avant toute création de bucket.
- `same_provider_other_region` : le point d'accès doit être chez le fournisseur du cluster et la région doit différer de `s3_primary_region`.
- `both` : `audit_sink_endpoint` est l'autre fournisseur, `audit_sink_secondary_endpoint` le même fournisseur dans une autre région.
- `COMPLIANCE` est refusé sans `audit_sink_compliance_ack = true` : un verrou compliance ne peut être défait par personne avant la fin de
  la rétention, et le bucket ne peut être vidé ni supprimé jusque-là.
- `GOVERNANCE` est le défaut. Une clé qui détient le droit de contournement peut encore retirer une version ; la paire du puits ne l'a jamais.
- Outscale n'est accepté comme puits **qu'après infra #377** (les paires dédiées ont été refusées par le magasin au lab 15B) ; d'ici là
  seules les clés de l'opérateur y fonctionneraient, ce qui annule la paire dédiée.
- COMPLIANCE a été prouvé appliqué chez Scaleway, OVH et Outscale (lab 22, partie B : suppression d'une version et deux changements de
  rétention refusés). Une fois une rétention d'un jour écoulée, supprimer la version puis le bucket a réussi chez les trois (2026-10-22,
  une version par bucket) ; une longue rétention et un bucket à nombreuses versions n'ont pas été essayés.

## 3. Le chemin des données

```
kube-apiserver --écrit--> /var/log/audit/kube/kube-apiserver.log (+ fichiers tournés)   (politique Talos par défaut, niveau Metadata)
        |  hostPath en lecture seule, décalages en octets, jamais dans le chemin d'écriture de l'apiserver
        v
audit-sink-shipper (DaemonSet, control planes seulement)  --restic backup --stdin-->  s3:<endpoint>/<bucket>/<prefix>/<node>/<AAAA-MM-JJ>
        |                                                                               (un dépôt restic par nœud et par jour)
        v
audit-sink-check (Deployment) liste le préfixe toutes les 5 minutes --> oa_audit_sink_ok, oa_audit_sink_last_object_age_seconds
```

- **Quels journaux, quel format.** Le fichier d'audit tel que l'apiserver l'a écrit (lignes JSON, lignes entières seulement). Aucune
  analyse, aucun filtrage, aucune réécriture : ce que contient le puits est ce que l'apiserver a dit.
- **Regroupement.** Toutes les `SHIP_INTERVAL` secondes (300 par défaut) l'expéditeur lit ce qui a été ajouté depuis son dernier décalage
  acquitté, coupé au dernier saut de ligne, au plus `SHIP_MAX_BYTES` (16 MiB par défaut) par morceau. Un morceau est un snapshot restic,
  marqué `oa-pos=<inode>:<début>:<fin>[:eof]` et du nom du nœud. `eof` marque le dernier morceau d'un fichier que l'apiserver a tourné.
- **Compression et chiffrement.** restic : compression (format de dépôt 2) et chiffrement côté client (AES-256 avec Poly1305-AES, clé
  dérivée par scrypt). Le chiffrement côté serveur du fournisseur s'y ajoute et n'est pas un contrôle que nous évaluons.
- **Clés d'objets.** Un dépôt par nœud et par jour UTC, `<prefix>/<node>/<AAAA-MM-JJ>/`. restic nomme ses objets par leur contenu
  (`data/`, `index/`, `snapshots/`, `keys/`, `config`) : la *date* est dans le préfixe, la *séquence* dans les étiquettes de snapshot
  (chiffrées mais listables par restic), pas dans les noms d'objets. Un lecteur trouve un jour par un listage de préfixe.
- **Acquittement avant d'avancer la position.** `restic backup` ne rend 0 qu'une fois l'objet snapshot stocké. L'expéditeur ne garde ni
  copie locale ni curseur local qui survive au pod : au démarrage il relit le dernier `oa-pos` depuis le puits (jusqu'à 8 jours de
  dépôts), donc **le puits est le curseur**. Un morceau n'est jamais sauté parce qu'un pod a redémarré, et renvoyé au plus une fois (un
  snapshot écrit dont l'acquittement s'est perdu est une plage en double, que le vérificateur accepte et compte).
- **Fichiers de verrou : la seule suppression.** `restic backup` prend puis retire un objet de verrou à chaque écriture, `--no-lock` ou non
  (lab 0.6.0, F2) : la paire a donc besoin de `DeleteObject`, accordé sur `<prefix>/*/locks/*` seulement là où le store accepte les bucket
  policies (Scaleway ; OVH ne peut pas le restreindre, section 4). Chaque cycle y laisse un marqueur de suppression, que `audit-sink-check.sh`
  ignore ; un marqueur ailleurs est signalé.
- **Verrou d'objet et rétention.** Le bucket est créé avec le verrou d'objet et une rétention par défaut (`audit_sink_lock_mode`,
  `audit_sink_retention_days`, 365 jours par défaut), versionnement actif, relu depuis le magasin par `oa_protect_bucket`. Un refus du
  fournisseur est une erreur dure pour ce bucket, pas un avertissement : classe A.

## 4. Clés et dépôt de garde

- **Mot de passe du dépôt.** Un mot de passe dédié de 48 caractères, généré par `seed-openbao.sh` la première fois (création seule,
  jamais renouvelé par une relance), écrit en `secret/audit/sink` avec le point d'accès, le bucket, la région et la paire S3. Ce **n'est pas**
  le mot de passe des dépôts de sauvegarde (`secret/backup/restic`) : un expéditeur compromis ne doit pas ouvrir les sauvegardes.
- **Séquestre.** `escrow-openbao.sh export` le chiffre aussi vers les clés OpenPGP des dépositaires (`audit-sink-password.gpg`, empreinte
  dans le reçu) quand `secret/audit/sink` existe, et `verify` le compare au mot de passe en service. Même garde que le mot de passe restic
  et mêmes détenteurs hors ligne. Sans le séquestre, un OpenBao perdu rend le puits illisible : le puits n'est lisible que comme cette copie.
- **Paire de clés S3.** Une paire distincte pour le puits (`OA_AUDIT_SINK_S3_ACCESS_KEY_ID` / `..._SECRET_ACCESS_KEY` ; pour le second
  puits `OA_AUDIT_SINK_SECONDARY_S3_*`), créée par l'opérateur d'après la recette (`scripts/ops/backup-key-recipe.sh <tfvars> audit-sink`).
  Droits : lister, lire, écrire, envoi multipart, et supprimer les verrous de restic (`<prefix>/*/locks/*`) seulement. **Retirés :** toute autre suppression, `DeleteObjectVersion`, versionnement, cycle de
  vie, changements de verrou et de rétention, suppression du bucket, tout autre bucket. Sans paire dédiée, le seed retombe sur les clés de
  l'opérateur et le dit clairement.
  **Exception, puits OVH d'un cluster OVH :** avec la paire dédiée définie, `ensure-buckets.sh` crée le bucket du puits avec cette paire (le projet OVH propre du puits), pas avec les clés du cluster ; la paire doit donc pouvoir créer un bucket et poser le verrou d'objet, ce qu'OVH ne peut de toute façon pas retirer (point suivant).
- **OVH n'a pas de politique de bucket par son API S3** : la paire d'un utilisateur OVH ne peut pas être limitée à un bucket, donc chez OVH
  la paire « dédiée » atteint encore les autres buckets de ce projet OVH. Isolez-la en donnant au puits son propre projet/utilisateur OVH,
  et lisez les droits dans l'API OVH (non vérifié). La recette l'imprime, et pour un puits OVH elle sort en code 2 tant que `OVH_SINK_PROJECT_ID` ne nomme pas ce projet (une attestation : elle ne peut pas le vérifier) ; `audit-sink-check.sh` échoue sur un marqueur de suppression qui est la version courante d'un objet sous le préfixe, sur la fenêtre `--days` comme ses autres contrôles (un marqueur sur un jour plus ancien n'est pas regardé) (infra #393).

## 5. Comportement en panne

- **Le chemin d'audit n'est jamais bloqué.** L'expéditeur ne fait que lire des fichiers. L'apiserver continue d'écrire dans son fichier
  local quoi que fasse le puits : aucun backend d'audit webhook n'est configuré, et il ne doit pas l'être (un webhook bloquant peut
  ralentir l'apiserver).
- **Puits injoignable.** L'expéditeur réessaie à chaque intervalle, ne garde rien de plus sur disque (son cache restic est un `emptyDir`
  plafonné à 256 MiB) et continue de lire depuis le décalage acquitté. **Le tampon, ce sont les fichiers tournés de l'apiserver sur le
  nœud**, bornés par sa rotation, pas par nous. Tant que le puits est en panne, le retard croît.
- **Alertes** (apps `vmrule-audit-sink.yaml`) : `AuditSinkDown` (la vérification, qui liste toutes les 5 minutes, échoue deux fois de suite : 10 à 12 minutes après la coupure ; c'étaient 10 minutes d'échecs et elle a sonné au bout de 16 min 41 s au laboratoire 23),
  `AuditSinkStale` (l'objet le plus récent d'un nœud a plus de 20 minutes), `AuditSinkShipperUnavailable` (un control plane n'a pas
  d'expéditeur actif), `AuditSinkCheckAbsent`. Un cluster dont tous les control planes sont à l'arrêt ne peut pas alerter : seul le
  heartbeat le couvre.
- **Rien de perdu après reprise** tient tant que la panne est plus courte que la fenêtre de rotation du fichier de l'apiserver. Après une
  panne plus longue, le plus ancien fichier tourné a disparu : l'expéditeur écrit un snapshot de trou explicite (`oa-gap=<inode>`), le
  vérificateur le signale, et l'alerte a sonné depuis longtemps.
- **Premier démarrage.** L'expéditeur envoie ce qu'il trouve (fichiers tournés d'abord, du plus ancien au plus récent), pas seulement les
  nouvelles lignes : un puits mis en service commence avec l'historique encore présent sur le nœud.

## 6. Vérification de la livraison

Deux niveaux. Dans le cluster, `audit-sink-check` liste le préfixe du puits avec la paire du puits et exporte `oa_audit_sink_ok` et, par
nœud, `oa_audit_sink_last_object_age_seconds` (d'après le `LastModified` du plus récent objet snapshot, sans déchiffrer). Cela prouve la
livraison, pas l'intégrité. Hors du cluster, `scripts/ops/audit-sink-check.sh` (opérateur, avec le mot de passe séquestré) liste une fenêtre
de temps, lit les étiquettes de snapshot, vérifie **l'absence de trou dans la suite des plages par nœud et par inode**, déchiffre et
analyse un échantillon, et relit le mode de verrou et la rétention. À lancer au moins chaque semaine, et après toute panne.

## 7. Limites assumées

- Le mot de passe et la paire S3 sont **dans le cluster** (l'expéditeur en a besoin pour écrire). Un cluster-admin qui les atteint peut
  **lire** le puits et **ajouter** des objets, y compris de faux snapshots. Il ne peut ni supprimer ni raccourcir une version verrouillée.
  Une conception à clé publique (cryptographie en écriture seule, par ex. age) fermerait le côté lecture ; elle demande une image avec cet
  outil et le client S3, ce que les images épinglées n'ont pas. Non fait.
- Le puits est une copie de ce que l'apiserver a écrit. Si les control planes sont compromis **avant** l'expédition de la ligne, elle peut
  être modifiée d'abord. La fenêtre est l'intervalle d'expédition (300 s par défaut).
- Un fichier tourné compressé (`.gz`) n'est pas expédié ; Talos ne compresse pas la rotation de l'audit par défaut. Le lab lit les options.
- Coût : stockage = rétention × volume (le journal d'audit d'un petit cluster est de l'ordre de quelques dizaines de MiB par nœud et par jour :
  NON VÉRIFIÉ, à mesurer au lab) plus le prix des requêtes, environ 3 snapshots × 288 intervalles × nœuds par jour.
- Temps : le `LastModified` d'un objet est l'horloge du fournisseur ; la métrique d'âge se fie à elle et à l'horloge du cluster pour `time()`.
- Pas une revendication de conformité ANSSI. Le verrou prouve la rétention côté stockage, pas l'intégrité de ce qui a été écrit.

## 8. Pas encore couvert

- **Journaux des nœuds.** `node_log_forwarding` envoie les journaux des services Talos et du noyau en TCP clair vers un récepteur : il n'y a pas
  de fichier à décalage stable à acquitter, donc la même garantie d'acquittement avant suppression demande un récepteur qui écrit des fichiers,
  exploité par l'opérateur. Non construit.
- **Journaux de flux.** L'export Hubble de Cilium est un fichier tournant par nœud ; l'expéditeur pourrait le lire avec un autre
  `SOURCE_GLOB`, mais sa rotation et son volume ne sont pas mesurés. Non construit.
- **Un second expéditeur pour le puits secondaire** est le composant `audit-log-sink-secondary` (apps), identique et indépendant.

## 9. Critères de réussite du laboratoire

1. **Livraison en moins de 10 minutes** après activation : chaque nœud control plane a un dépôt du jour et un snapshot de moins de
   `SHIP_INTERVAL` + 2 minutes ; `oa_audit_sink_ok` vaut 1 et l'âge est sous 600 s pour chaque nœud.
2. **Aucun trou sur une fenêtre** : `audit-sink-check.sh` sur 24 heures rapporte 0 trou et 0 plage manquante par nœud et par inode, y compris
   à travers au moins une rotation du fichier de l'apiserver (en forcer une sur un cluster jetable en baissant la taille de rotation) et un
   redémarrage du pod expéditeur.
3. **Verrou relu** : le mode et les jours lus depuis le magasin égalent le tfvars, sur chaque puits ; la suppression d'une version et le
   raccourcissement de la rétention avec la paire du puits sont refusés.
4. **Droits** : avec la paire du puits, une suppression, `put-bucket-versioning` et `put-object-lock-configuration` sont refusés ; un envoi fonctionne.
5. **Déchiffrement** : avec le seul mot de passe séquestré (pas la copie d'OpenBao), le script restaure un snapshot et les lignes s'analysent
   comme des événements d'audit.
6. **Exercice de panne du puits** (bloquer le FQDN du puits par une politique jetable pendant 40 minutes) : `AuditSinkDown` sonne en moins de
   15 minutes et `AuditSinkStale` en moins de 25 ; `kubectl` continue de fonctionner (le chemin de l'apiserver n'est pas bloqué ; son fichier
   d'audit continue de grossir) ; l'usage disque de l'expéditeur reste sous son plafond ; après déblocage, le retard est expédié et le script
   ne rapporte aucun trou sur la fenêtre de la panne.
7. **Fenêtre de rotation** : lire les options d'audit de l'apiserver sur un control plane Talos et noter la panne maximale que le nœud absorbe.
8. **Réseau** : une connexion de l'expéditeur vers tout autre hôte que le puits est refusée ; la politique refuse un autre hôte de bucket.
9. **Both** : avec `both`, arrêter un seul puits : son alerte sonne, l'autre continue de recevoir.

## 10. Mesuré au laboratoire 23 (cluster Scaleway, puits OVH, 2026-10-22)

Un cluster, une journée, `other_provider`, GOVERNANCE 1 jour, un identifiant OVH dédié pour la paire, le mot de passe du dépôt mis en séquestre
avec deux clés OpenPGP jetables et relu depuis le séquestre (pas depuis OpenBao).

| critère | résultat | chiffres |
|---|---|---|
| 1 livraison en moins de 10 minutes | réussi | composant appliqué à 11:50, premier instantané à 11:51:57, `oa_audit_sink_ok` à 1 et âge sous 600 s sur les 3 nœuds à 11:57 |
| 2 aucun trou sur une fenêtre d'au moins 2 heures, à travers une rotation et un redémarrage | réussi | `audit-sink-check.sh --days 1` sur 2 h 29 : 5040 morceaux, aucun trou, 0 plage manquante ; 7 rotations du fichier de 100 Mo, 3 redémarrages de l'expéditeur, une panne du puits de 40 minutes, des pertes de nœuds et de zone dans la fenêtre |
| 3 verrou relu | réussi | versionnement activé, GOVERNANCE, 1 jour, comme le tfvars |
| 4 droits de la paire du puits | partiel | le dépôt marche ; la suppression d'une version est refusée (par le verrou) ; `put-bucket-versioning` refusé (par le verrou, pas par la paire) ; la suppression simple et la configuration du verrou sont ACCEPTÉES chez OVH (section 4) |
| 5 déchiffrement avec le seul mot de passe séquestré | réussi | les trois derniers morceaux de chaque nœud restaurés, chaque ligne est un évènement d'audit JSON |
| 6 exercice de panne, 40 minutes | partiel | `kubectl` a répondu en 0,17-0,33 s tout du long ; répertoire de travail de l'expéditeur 19-32 Mo sur 384 Mi ; `AuditSinkStale` en alerte 22 min après la coupure (limite 25) ; `AuditSinkDown` en alerte après **16 min 41 s : pas dans les 15** (intervalle de vérification 5 + `for` 10 + évaluation) : la règle est maintenant `for: 5m` ; le retard (environ 190 Mo par nœud, deux rotations) a été expédié en 4 à 8 minutes et le script ne signale aucun trou |
| 7 fenêtre de rotation | relevé | `--audit-log-maxsize=100 --audit-log-maxbackup=10 --audit-log-maxage=30` (Talos) : une rotation toutes les 20 à 33 minutes sur un laboratoire chargé (3 à 5 Mo/min), donc un nœud absorbe environ 1 Go, de 3,5 à 5 heures à ce rythme, avant que le plus ancien fichier soit supprimé sans avoir été expédié |
| 8 réseau | réussi | depuis l'expéditeur, l'hôte S3 d'un autre fournisseur, un hôte quelconque et la cible de redirection du puits expirent tous |
| 9 les deux | non observé | |

**Défaut trouvé par le laboratoire, corrigé dans OpenAether-apps :** l'expéditeur poursuivait le fichier d'audit qui grandit (chaque dépôt prend un
instant, le fichier a grandi entre-temps), si bien que son cycle de 300 s ne finissait jamais : un instantané toutes les une à deux secondes
(environ 1000 par nœud en 45 minutes), et sa sonde de vivacité (aucun cycle terminé en 45 minutes) le tuait. Un cycle expédie maintenant ce que le
fichier contenait à son début.

**Limite mesurée chez OVH (section 4, infra #393) :** la paire « dédiée » liste et lit tous les seaux du projet, sa suppression simple écrit un marqueur de
suppression (la version reste) et elle peut modifier la rétention par défaut du seau. Elle ne peut ni supprimer ou raccourcir une version verrouillée,
ni changer le versionnement d'un seau verrouillé.

Non prouvé : `same_provider_other_region` et `both` ; COMPLIANCE sur le puits ; un puits chez Outscale ; la fenêtre de rotation d'un cluster au repos ;
les journaux des nœuds et de flux (section 8).

## 11. Ce que la 0.6.0 ferme, et comment (conception seule : rien ci-dessous n'a tourné)

**Périmètre.** #318 nomme trois flux ; seul le journal d'audit de l'API Kubernetes est expédié (section 8). L'issue se ferme sur ce flux dès que 11.5 est
tenu ; les journaux des nœuds et de flux passent dans leur propre issue au lieu de garder #318 ouverte des mois. `same_provider_other_region`, `both`,
COMPLIANCE et un puits Outscale restent listés comme non prouvés.

**11.1 L'alarme vit dans le cluster qu'elle surveille.** `AuditSinkDown`, `AuditSinkStale` et le Deployment de contrôle sont des objets du cluster : un
cluster-admin, l'attaquant même pour qui le puits existe, peut supprimer la règle et rien ne sonne (la section 5 ne couvre que la panne de tous les
plans de contrôle). L'alarme qui compte tourne donc **hors du cluster** : `audit-sink-check.sh` sur un minuteur de l'hôte opérateur ou bastion, toutes les
5 minutes, avec une **paire de clés « guetteur » qui peut lister et lire les versions mais ne rien écrire**, détenue là seulement (jamais dans OpenBao,
jamais la paire de l'expéditeur). `audit-sink-check.sh --no-decrypt` est ce mode (verrou, marqueurs de suppression,
âge du plus récent objet par nœud face à `--max-age`, sans mot de passe ; testé sur maquette seulement). L'exécution hebdomadaire complète avec le mot de passe en séquestre reste à l'opérateur.
`scripts/ops/audit-sink-watch.sh` l'enveloppe pour le minuteur (`scripts/ops/systemd/audit-sink-watch.{service,timer}`, toutes les 5 minutes) : il alerte au premier échec puis chaque heure tant que ça dure (webhook `OA_WATCH_ALERT_URL` ou commande `OA_WATCH_ALERT_CMD`), le dit une fois au retour au vert, et pingue `OA_WATCH_HEARTBEAT_URL` à chaque passage au vert ; ce doit être un service externe de type dead-man, pour qu'un hôte ou un minuteur mort soit aussi remarqué. Notification et heartbeat sortent de l'hôte, jamais du cluster ; la sortie fermée du bastion doit autoriser l'hôte du puits et ces points d'arrivée. **Non prouvé :** un vrai store, une vraie notification et un vrai service dead-man (lab Scaleway 0.6.0, 11.5 point 2) ; aujourd'hui, maquette seulement (`test-audit-sink-watch.sh`). **Délai :** un passage toutes les 5 minutes et un âge maximal de 600 s (deux intervalles d'expédition) signalent une coupure en 5 à environ 15 minutes (jusqu'à environ 16 avec la précision du minuteur et la durée du passage). Calculé, pas encore testé sur un vrai cluster : les valeurs précédentes (10 minutes, 1200 s) l'ont signalée au bout de 19 min 54 s au lab M5 Scaleway (2026-12-21, n = 1). Un seul cycle d'expédition en échec suffit désormais à sonner.

**La paire du guetteur :** `scripts/ops/backup-key-recipe.sh <tfvars> audit-sink-watch` (`audit-sink-secondary-watch` pour le second puits) affiche ses droits :
lister, lire le versionnement et le verrou, aucun objet. Un bucket a **une seule** politique et `put-bucket-policy` la remplace en entier : celle qui est affichée
contient donc les déclarations de l'expéditeur et celles du guetteur (`PAIR_PRINCIPAL`, `WATCHER_PRINCIPAL`) ; donner les deux à chaque relance de l'un ou l'autre.
Les noms d'action sont ceux que Scaleway documente ; cette politique affichée n'a pas été appliquée à un store (les labs 0.6.0 en utilisaient une écrite à la main).
Chez OVH, rien ne restreint la paire (#379).

**11.2 #393, en quatre couches.**

| Couche | Quoi | État |
|---|---|---|
| Prévenir | un puits OVH seulement dans **son propre projet et utilisateur OVH** ; la recette sort en 2 sans `OVH_SINK_PROJECT_ID` | fait (attestation, pas un contrôle) |
| Réduire | apparier un cluster avec un puits chez un fournisseur dont le S3 accepte les politiques de seau (Scaleway : NON VÉRIFIÉ ici), une politique refusant à la paire tout `Delete*`, le versionnement, le verrou, la rétention et tout autre seau ; les clusters OVH utilisent alors Scaleway, l'inverse du lab 23 | conception ; un lab doit montrer les refus |
| Détecter | le guetteur de 11.1 sonne sur un marqueur de suppression courant et sur une rétention par défaut différente du tfvars (ce que la paire peut encore faire sur OVH) | contrôle existant (2b, verrou) ; planifié et notifiant hors cluster par les unités ci-dessus, maquette seulement |
| Dire | la paire OVH partagée avec d'autres seaux, ou sans projet propre, est documentée comme pouvant les lire et aveugler un lecteur | fait (section 4) |

**11.3 Dépôt de garde, une ligne chacun.** Paire d'écriture : l'expéditeur, dans OpenBao `secret/audit/sink`. Paire guetteur : l'hôte opérateur seulement, liste et lecture.
Mot de passe du dépôt : OpenBao et le séquestre (`audit-sink-password.gpg`). Droit de contournement GOVERNANCE : **personne** ; retirer une version verrouillée exige les
identifiants du propriétaire du compte, gardés hors ligne. Rétention 365 jours et GOVERNANCE restent les défauts ; en changer est la décision du mainteneur.

**11.4 Coût et latence ne sont pas mesurés.** Le lab doit relever les octets stockés par nœud et par jour, les requêtes par jour et le retard de l'expéditeur
(première ligne d'un nœud jusqu'à son snapshot) ; les prix se lisent dans les grilles des fournisseurs le jour même, ils ne se supposent pas.

**11.5 Ce qui les ferme, au lab Scaleway de la 0.6.0 (cloud réel, puits OVH dans son propre projet) :**

1. Les critères 1 à 6 de la section 9 passent de nouveau sur les têtes 0.6.0, guetteur en marche.
2. **Alarme hors cluster :** règles du cluster supprimées (`kubectl delete vmrule`), une coupure de 20 minutes du puits fait sonner le guetteur en moins de 15 minutes.
3. **#393 :** avec la paire d'un projet OVH dédié, `aws s3 ls` ne liste que le seau du puits ; un `delete-object` simple et un `put-object-lock-configuration` faits avec elle sont signalés par l'exécution suivante du guetteur.
4. **Drill d'incident :** les actions d'un cluster-admin sont reconstituées depuis le puits seul après suppression de l'audit du cluster ([`drill-plan.fr.md`](drill-plan.fr.md), I1).

Si 3 échoue (le projet n'est pas isolé), #393 reste ouverte avec le constat ; #318 se ferme sur 1, 2 et 4.
