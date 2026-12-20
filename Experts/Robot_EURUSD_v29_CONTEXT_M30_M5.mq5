#property strict
#property version "1.358"
#property description "v29 EURUSD autonomous M5 direct-break and liquidity-sweep engine; demo guard."

// Six modules physiques. Persistence intègre les dépendances dans l'ordre requis.
#include "Include/V29/V29_Common.mqh"
#include "Include/V29/V29_Persistence.mqh"

#define EA_MAGIC_NUMBER 2026120801
