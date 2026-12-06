# Suivi du projet — Robot MT5 v28

Dernière mise à jour : 2026-12-06 (relecture technique)  
Branche de travail : `development/v28-eurusd`  
Périmètre de la première phase : EURUSD uniquement, un terminal MT5 sur le VPS, compte Exness démo.

## État général

| Étape | État | Commentaire |
|---|---|---|
| Cahier maître v28 et décisions fonctionnelles | [x] Validé | Les cinq décisions d'architecture ont été acceptées. |
| Préservation de l'ancien prototype et de `main` | [x] Préservés | Le développement se fait sur une branche séparée. |
| Modules de base et de coordination | [x] Créés | Identité du compte, verrou global, persistance des setups. |
| Analyse de structure H4/H1/M30/M5 | [x] Codée | Pipeline intégré, à valider en conditions MT5. |
| Gestion du risque et garde-fous du compte | [x] Codée | Risque par trade, plafond agrégé, limite de positions, compte démo. |
| Filtre news et FVG optionnel | [x] Codés | FVG désactivé par défaut. |
| Exécution, réconciliation et protection SL | [x] Codées | À tester impérativement avec le Strategy Tester et le compte démo. |
| Gestion des positions et pause après pertes | [x] Codées | Gestion par plan persistant, BE/trailing selon paramètres. |
| Assemblage en un seul fichier EA | [x] Réalisé | `Experts/Robot_EURUSD_v28_INTEGRATED.mq5`. |
| Contrôle statique de cohérence | [x] Réalisé | 87 fonctions, 26 types, aucun doublon, aucun appel V28 non résolu, aucune inclusion externe, délimiteurs et préprocesseur équilibrés. |
| Compilation MetaEditor | [ ] À faire | Pas d'accès à un compilateur MetaEditor dans cet environnement. |
| Correction des erreurs/avertissements du compilateur | [ ] À faire | Dépend du résultat de la compilation réelle. |
| Backtest Strategy Tester | [ ] À faire | Aucun résultat de backtest n'est disponible. |
| Test démo en conditions réelles | [ ] À faire | À faire après compilation et backtest. |
| Validation finale avant toute utilisation réelle | [ ] À faire | Aucune autorisation de passage en réel à ce stade. |

## Fichiers importants

- EA intégré : `Experts/Robot_EURUSD_v28_INTEGRATED.mq5`
- Modules séparés : dossier `Modules/`
- Ancien prototype : conservé séparément, non utilisé comme base de la v28.
- README : décrit le périmètre et les limites de validation.

## Contrôles statiques effectués

- 14 modules récupérés depuis la branche de travail.
- 65 fonctions internes de modules identifiées.
- Aucun appel interne V28 non résolu détecté dans les modules.
- Aucun nom de fonction de module dupliqué détecté.
- Aucun nom de type (enum/struct) dupliqué détecté.
- Une seule définition de chacun des handlers `OnInit`, `OnDeinit`, `OnTick`, `OnTimer`, `OnTradeTransaction`.
- Équilibre des accolades et des directives préprocesseur vérifié.
- Correction apportée : après redémarrage du terminal, le robot exige une structure M5 confirmée après le redémarrage.
- Correction apportée : le mode TP structurel recherche maintenant un swing M30 opposé confirmé avant le signal.
- Garde-fou ajouté : un état d'exécution incertain déclenche un blocage global persistant partagé par les instances du même terminal.
- Garde-fou ajouté : si l'état IN_PROGRESS ne peut pas être enregistré avant l'envoi, l'ordre n'est pas envoyé.
- Après redémarrage, un état IN_PROGRESS restauré bloque les nouvelles entrées jusqu'à réconciliation manuelle de l'historique du compte.

- Six directives `#include` résiduelles ont été retirées du fichier autonome (les 14 modules sont déjà intégrés).
- La persistance M30 vérifie maintenant un identifiant de révision avant/après lecture afin de rejeter les instantanés incohérents.
- Sous le verrou global, le robot relit le setup persistant et vérifie qu'il est toujours confirmé, non traité et non annulé.
- Sous le verrou, le robot recalcule le biais H4 et vérifie la dernière clôture M30 contre le swing protégé.
- Une invalidation M30 après confirmation annule le déclencheur M5 en attente.
- Le volume et le TP intègrent un tampon de prix défavorable; après exécution, le risque réel du prix moyen d'ouverture est recalculé. Si le budget est dépassé, le robot tente une fermeture d'urgence et bloque les nouvelles entrées si la fermeture n'est pas confirmée.
- Une réponse serveur de rejet confirmée n'est plus enregistrée comme exécution incertaine.
- Limite MQL5 confirmée dans la documentation officielle : en Market/Exchange Execution, les champs prix et déviation peuvent être ignorés; la vérification du risque après exécution est donc intégrée.

Ces contrôles sont des vérifications statiques. Ils ne prouvent ni la compilation, ni l'absence de bugs d'exécution, ni la rentabilité.

Le blocage global persistant est volontairement conservateur. Il ne doit être effacé dans les Variables globales de MT5 qu'après vérification de l'historique, des ordres actifs et des positions EA. Ne pas le supprimer simplement pour relancer le robot.

## Prochaine action exacte

1. Télécharger `Experts/Robot_EURUSD_v28_INTEGRATED.mq5` depuis cette branche.
2. Le placer dans `MQL5/Experts/` sur le VPS.
3. Ouvrir MetaEditor et compiler.
4. Copier ici le texte complet de l'onglet **Erreurs** (y compris les avertissements) pour correction.
5. Ne pas activer les nouvelles entrées et ne pas lancer sur un compte réel avant validation.

## Règles de sécurité maintenues

- `InpEnableNewEntries=false` par défaut.
- Le code refuse l'ouverture de nouvelles positions hors compte démo.
- Première phase : EURUSD seulement.
- Aucun résultat de compilation, backtest ou forward test ne doit être déclaré avant qu'il ait réellement été obtenu.
