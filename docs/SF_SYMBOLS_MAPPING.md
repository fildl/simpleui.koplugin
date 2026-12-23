# Corrispondenza SF Symbols ↔ SimpleUI Icon Pack

Questo documento tiene traccia di tutti gli **Apple SF Symbols** utilizzati e utilizzabili all'interno di **SimpleUI (KOReader)**, con il rispettivo nome slot atteso per gli **Icon Pack**, la funzione nella UI e lo stato di completamento nel pack `applesymbols`.

> **Stato attuale del pack `applesymbols`:**
> * **Titlebar (Barra Superiore):** 7/7 (100%) ✅
> * **Paginazione nativa:** 4/4 (100%) ✅
> * **Statistiche & Reading Insights:** 8/8 (100%) ✅
> * **Quick Actions (Barra Inferiore):** 16/19 (84%) ⏳
> * **Touch Menu Tab Bar:** 1/9 (Avviata) ⏳

---

## 1. Quick Actions (Barra Inferiore / Bottombar)

| SF Symbol Apple | Nome File Slot SimpleUI | Descrizione / Funzione | Stato in `applesymbols` | Note |
| :--- | :--- | :--- | :---: | :--- |
| `house.fill` | `sui_action_homescreen.svg` | Home Screen | ✅ Presente | Già attivo |
| `books.vertical.fill` | `sui_action_library.svg` | Libreria / File Browser | ✅ Presente | Già attivo |
| `chart.bar.xaxis` | `sui_action_stats_calendar.svg` | Statistiche di lettura | ✅ Presente | Già attivo |
| `wifi` | `sui_action_wifi_toggle.svg` | Attiva/Disattiva Wi-Fi | ✅ Presente | Già attivo |
| `power` | `sui_action_power.svg` | Menu spegnimento / sospensione | ✅ Presente | Già attivo |
| `gearshape.fill` | `sui_action_settings.svg` | Impostazioni SimpleUI | ✅ Presente | Già attivo |
| `book.pages.fill` | `sui_action_continue.svg` | Continua lettura libro corrente | ✅ Presente | Perfetta per "Continua" (libro con pagine) |
| `clock.fill` | `sui_action_recent.svg` | Letture recenti (*Recent*) | ✅ Presente | Orologio |
| `clock.arrow.trianglehead.counterclockwise.rotate.90` | `sui_action_history.svg` | Cronologia di lettura (*History*) | ✅ Presente | Orologio con freccia |
| `shuffle` | `sui_action_random_document.svg` | Apri documento casuale | ✅ Presente | Frecce incrociate |
| `bookmark.fill` | `sui_action_bookmark_browser.svg` | Gestore segnalibri | ✅ Presente | Segnalibro pieno |
| `heart.fill` | `sui_action_favorites.svg` | Preferiti (*Favorites*) | ✅ Presente | Cuore pieno |
| `magnifyingglass` | `sui_action_search_library.svg` | Cerca nella libreria | ✅ Presente | Lente di ingrandimento |
| `person.2.fill` | `sui_action_browse_authors.svg` | Sfoglia per autore | ✅ Presente | Sfoglia autori |
| `books.vertical.circle` | `sui_action_browse_series.svg` | Sfoglia per serie | ✅ Presente | Sfoglia serie |
| `tag.fill` | `sui_action_browse_tags.svg` | Sfoglia per tag | ✅ Presente | Sfoglia tag |
| `square.stack.3d.up.fill` | `sui_action_collections.svg` | Collezioni | ⏳ Da creare | Suggerito: `square.stack.3d.up.fill` o `folder.fill` |
| `sun.max.fill` | `sui_action_frontlight.svg` | Luminosità / Luce frontale | ⏳ Da creare | Suggerito: `sun.max.fill` |
| `moon.fill` | `sui_action_night_mode.svg` | Modalità notte (inversione) | ⏳ Da creare | Suggerito: `moon.fill` o `circle.righthalf.filled` |

---

## 2. Barra del Titolo (Titlebar)

Tutte le icone della barra superiore sono attualmente complete nel tuo pack:

| SF Symbol Apple | Nome File Slot SimpleUI | Descrizione / Funzione | Stato in `applesymbols` |
| :--- | :--- | :--- | :---: |
| `line.3.horizontal` | `sui_menu.svg` | Menu principale (in alto a destra) | ✅ Presente |
| `magnifyingglass` | `sui_search.svg` | Pulsante ricerca | ✅ Presente |
| `chevron.left` | `sui_back.svg` | Pulsante indietro / ritorno | ✅ Presente |
| `folder.fill` | `sui_browse_normal.svg` | Sfoglia libreria (modalità standard/cartelle) | ✅ Presente |
| `person.fill` | `sui_browse_author.svg` | Sfoglia libreria (per autore) | ✅ Presente |
| `books.vertical.fill` | `sui_browse_series.svg` | Sfoglia libreria (per serie) | ✅ Presente |
| `tag.fill` | `sui_browse_tags.svg` | Sfoglia libreria (per tag) | ✅ Presente |

---

## 3. Paginazione e Navigazione (Chevrons & Navpager)

| SF Symbol Apple | Nome File Slot SimpleUI | Descrizione / Funzione | Stato in `applesymbols` |
| :--- | :--- | :--- | :---: |
| `chevron.left` | `sui_pager_prev.svg` | Pagina precedente (paginazione KOReader) | ✅ Presente |
| `chevron.right` | `sui_pager_next.svg` | Pagina successiva (paginazione KOReader) | ✅ Presente |
| `chevron.left.to.line` / `backward.end` | `sui_pager_first.svg` | Prima pagina | ✅ Presente |
| `chevron.right.to.line` / `forward.end` | `sui_pager_last.svg` | Ultima pagina | ✅ Presente |
| `chevron.left` | `sui_navpager_prev.svg` | Navpager precedente (barra inferiore) | ⏳ Da creare |
| `chevron.right` | `sui_navpager_next.svg` | Navpager successivo (barra inferiore) | ⏳ Da creare |

---

## 4. Schede del Touch Menu (Touch Menu Tab Bar)

Le schede superiori del menu nativo di KOReader (accessibili nel File Browser e durante la lettura):

| SF Symbol Consigliato | Nome File Slot SimpleUI | Scheda Menu KOReader | Stato | Note |
| :--- | :--- | :--- | :---: | :--- |
| `slider.vertical.3` | `sui_tab_main.svg` | Scheda Menu principale | ✅ Presente | Scelta utente: `slider.vertical.3` (preferita all'hamburger `line.3.horizontal`) |
| `gearshape` | `sui_tab_setting.svg` | Scheda Impostazioni | ⏳ Opzionale | Ingranaggio classico |
| `wrench.and.screwdriver` | `sui_tab_tools.svg` | Scheda Strumenti | ⏳ Opzionale | Chiave e cacciavite |
| `magnifyingglass` | `sui_tab_search.svg` | Scheda Ricerca | ⏳ Opzionale | Lente di ingrandimento (duplicabile da `sui_search.svg`) |
| `slider.horizontal.3` | `sui_tab_fm_settings.svg` | Impostazioni File Browser | ⏳ Opzionale | Solo File Browser |
| `list.bullet.indent` | `sui_tab_navigation.svg` | Navigazione Reader (Indice TOC) | ⏳ Opzionale | Solo Reader |
| `textformat.size` | `sui_tab_typeset.svg` | Impostazioni carattere/impaginazione Reader | ⏳ Opzionale | Solo Reader (le due "A") |
| `arrow.backward.to.line` | `sui_tab_filebrowser.svg` | Torna al File Browser dal Reader | ⏳ Opzionale | Solo Reader |
| `slider.horizontal.2.square.on.square` | `sui_tab_qs_panel.svg` | Scheda Quick Settings iniettata da SimpleUI | ⏳ Opzionale | Centro di Controllo |

---

## 5. Icone Statistiche & Reading Insights (Slot `sui_stat_*`)

Queste icone supportano la sostituzione diretta tramite file `.svg` negli **Icon Pack** (o tramite mapping in `pack.lua`). Vengono usate nei badge delle sezioni di **Reading Insights**, nella finestra **Streak** (titolo, serie e calendario) e nelle card di **Reading Stats** sulla Home Screen:

| SF Symbol Apple | Nome File Slot SimpleUI | Descrizione / Dove Compare | Stato in `applesymbols` | Glifo Fallback |
| :--- | :--- | :--- | :---: | :---: |
| `flame.fill` | `sui_stat_streak.svg` | Serie di lettura attuale (*Current streak*), titolo finestra Streak | ✅ Presente | `\u{F490}` |
| `trophy.fill` | `sui_stat_trophy.svg` | Miglior serie di lettura (*Best streak*) | ✅ Presente | `\u{EC3B}` |
| `clock.fill` | `sui_stat_clock.svg` | Tempi di lettura (*Oggi, Settimana, Mese, Anno, Medie, Sessione*) | ✅ Presente | `\u{E385}` |
| `doc.text` / `doc.plaintext` | `sui_stat_page.svg` | Pagine lette (*Oggi, Settimana, Mese, Anno, Medie, Totale*) | ✅ Presente | `\u{F40E}` |
| `chart.bar.xaxis` | `sui_stat_chart.svg` | Grafico Reading Insights, grafici *Questa settimana* e *Mese per mese* | ✅ Presente | `\u{E829}` |
| `calendar` | `sui_stat_calendar.svg` | Riquadri attività, giorni letti, mese per giorno | ✅ Presente | `\u{ED77}` |
| `snowflake` | `sui_stat_freeze.svg` | Serie congelata (*Freeze streak*) | ✅ Presente | `\u{F2DC}` |
| `book.closed` | `sui_stat_book.svg` | Libri completati (*Books finished*) | ✅ Presente | `\u{F401}` |

---

## 6. Lockscreen PIN Keypad (Slot `sui_pin_*`)

Rilevate automaticamente dalla stessa cartella dell'icon pack attivo (`applesymbols/`), con fallback vettoriale anti-aliased se assenti:

| SF Symbol Apple | Nome File Slot SimpleUI | Descrizione / Funzione | Stato in `applesymbols` |
| :--- | :--- | :--- | :---: |
| `delete.backward.fill` | `sui_pin_backspace.svg` | Cancella ultima cifra sul tastierino PIN | ⏳ Da aggiungere |
| `xmark` | `sui_pin_cancel.svg` | Annulla configurazione/cambio PIN | ⏳ Da aggiungere |
