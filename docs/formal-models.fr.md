# Modèles formels des deux séquences risquées

> Version française. English version (canonical): [formal-models.md](formal-models.md).

Deux séquences peuvent perdre des données ou l'API si leurs étapes se croisent dans le mauvais ordre : la reconstruction depuis une
sauvegarde, et le remplacement des control planes. Chacune a un modèle TLA+ dans [`formal/`](../formal/), et TLC explore **tous** les
ordres que le modèle permet entre les étapes, les CronJobs, Flux, les pannes et les reprises de l'opérateur.
`scripts/dev/test-formal-models.sh` les lance (environ 10 s, dans `task test-scripts`, donc bloquant en CI) ; `TRACE=1` affiche les
contre-exemples pas à pas.

## Ce que dit un résultat vert

- **Le modèle** n'a pas de mauvais ordre. Il a été écrit en lisant les scripts ; rien ne traduit l'un vers l'autre. Le harnais vérifie
  que les lignes dont un modèle dépend existent encore, dans l'ordre, et passe au rouge quand elles bougent : corriger le modèle, puis l'ancre.
- **Les défauts connus sont retrouvés.** Remis en place, chacun fait échouer TLC : archiver sous le nom du cluster mort (apps #153), la
  Kustomization parente reprise trop tôt (#426), une seconde restauration raft (#436), un remplacement sans attente de l'apiserver ou dans
  l'ordre des index (#42).

## Ce qu'il ne peut pas dire

- **Aucune durée.** Une coupure est un état qui existe ou non. 13 s, 55 s, un RTO : seul un lab les mesure.
- **Rien sur l'intérieur d'un composant** : pourquoi un pod OpenBao reste scellé (#436), si un cloud répond, si PostgreSQL, barman, etcd
  ou restic se comportent comme supposé. Ce sont des hypothèses, écrites en commentaire à côté de chaque action.
- **Des bornes** : 3 reconstructions, 3 control planes (5 pour une ligne), 2 pannes. Les workers, Longhorn, le scénario du snapshot etcd,
  `--dead` et une reconstruction chez un autre provider ne sont pas modélisés.

## Reconstruction depuis une sauvegarde (`DisasterRecovery.tla`)

Avec la chaîne livrée, pour `--db-source pitr` et `dump`, abandonnée et recommencée à n'importe quelle étape : « chain complete » n'est
jamais dit d'une base sans les données, l'archive du cluster mort est intacte, et le dernier dump n'est jamais une base vide. Cela suppose
que l'opérateur donne la bonne `--source-generation`, et ne reprenne pas `backup-databases` à la main sur une reconstruction abandonnée.

Deux ordres cassaient cela et sont corrigés. Barreau : mocké, plus le contrôle canari lancé à la main sur un vrai PostgreSQL 18 ; **aucun lab**.

| Ordre | Ce qui arrivait | Correction |
|---|---|---|
| Une reconstruction est abandonnée avant ou pendant `dbs`, une seconde démarre | La seconde repartait de l'archive de la première : une base vide ou à moitié chargée, avec sa propre chaîne canari, annoncée comme restaurée | `generation` s'arrête et demande `--source-generation` |
| `cnpg-dump` (02:47) tourne entre `resume` et `dbs --db-source dump` | `latest` devenait un dump de la base vide, et passait le contrôle canari | `backup-databases` est retenu jusqu'au chargement des bases |

`dbs` refuse aussi une base qui ne contient aucune table hors canari. Les archives et dumps plus anciens n'étaient jamais écrasés : une mauvaise restauration pouvait être refaite.

Il reste un chemin connu vers une seconde restauration raft (#436) : `kubectl exec` échoue alors qu'OpenBao a appliqué le snapshot, et la
chaîne reprend à `openbao`. Avant de reprendre, regarder les pods ; si le snapshot est en place, reprendre avec `--from-step shares`.

## Remplacement des control planes (`ControlPlaneRoll.tla`)

- **Sans panne**, etcd garde son quorum, son leader n'est jamais arrêté, et un seul control plane est sorti à la fois.
- **Avec jusqu'à deux pannes et une machine refusée**, le script ne sort jamais un second control plane, et etcd retrouve son quorum dès
  que les machines en panne reviennent : pas de restauration de snapshot.
- **Limite : avec 3 control planes, une panne de plus pendant un remplacement arrête l'API** jusqu'au retour de cette machine. Avec 5, non.
- **Limite : le script n'interroge pas le load balancer.** Si deux nœuds reconstruits étaient encore hors rotation quand le troisième part,
  aucun backend ne servirait. Il faudrait un contrôle de santé plus lent qu'un remplacement entier (des minutes contre des dizaines de
  secondes) : possible dans l'ordre, jamais vu.
- **Les 55 s de #42 ne s'expliquent pas par l'ordre du script.** Elles sont apparues au PREMIER remplacement, où un backend qui sert reste
  en rotation dans tous les états du modèle, quel que soit le retard du load balancer. La cause est dans ce que le modèle laisse de côté :
  le load balancer lui-même, le réseau, le temps de réaction d'etcd, ou la sonde.
- **Corrigé** : un remplacement arrêté après la destruction disait « re-run to resume », ce que son propre contrôle préalable refuse (il
  manque un membre). Il affiche maintenant la commande `task cluster-replace-node` qui est acceptée.
