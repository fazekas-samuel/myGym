# myGym natív iOS kliens: felmérés és terv

2026-11-24. Csak olvasva néztem meg a `~/Projects/myGym` (`dev`, 810a1cbd) és a `~/Projects/mySleep` (47705f9) repót, egyikben sem módosítottam semmit. A sorszámok a repóból valók (`wc -l`, tesztfájlok nélkül).

## Állapot és döntések

- **2026-11-24, a tulajdonos döntése: teljes port.** A natív app idővel mindent tud, amit a fork webes buildje (a kikapcsolt részek – coach, check-in, android, guest, analysis – kivételével). A lenti v1 (M0–M7) marad az első lépés; utána jön M8: rutinszerkesztő, M9: Measurements és Progress photos, M10: a Settings többi része (import/export, mentés). A „v2” jelölés a táblázatban ezt a sorrendet jelenti, nem azt, hogy kimarad.
- **M0 kész (2026-11-24):** `MyGym.xcodeproj`, `GymKit` csomag, `scripts/test.sh` (GymKit, UI-tesztek a „iPhone 11 Pro Max test” szimulátoron, Release build), demó mód, minden fület megnyitó UI-teszt, kontrasztaudit világosban és sötétben, `renew-on-iphone.sh` és `install-renew-schedule.sh`. A telefonra még nincs telepítve.
- **M1 kész (2026-11-24):** `JSON` (nyers érték; a `true` és az `1` külön marad; az egész számok, így az ezredmásodperces időbélyegek is, pontosan íródnak vissza), `GymDocument` (nyers objektum, típusos olvasók a web DEF alapértékeivel), `DocumentFile` (atomikus írás; az olvashatatlan fájlt félreteszi, nem írja felül). Tesztek: a web demó-profilja, a szerződés és egy szélsőeset-fájl körbeírva JSON-ként egyenlő; egy kb. 560 KB-os profil olvasása és írása 25–25 ms (Debug, Mac). A fixture-öket a `scripts/gen-goldens.mjs` írja a myGym kódjából. Az App Group csak az M6-nál (Live Activity) kell, addig az app saját mappája elég.
- **M2 folyamatban (2026-11-24-től).** Módszer: a web JS-e az orákulum. A `scripts/parity/<modul>.mjs` a web saját függvényeit futtatja több ezer generált (szándékosan „koszos”) bemeneten, a `Parity/<modul>.json`-be írja a válaszokat, a `ParityTests` a Swift-porttól ugyanazt várja. A `JS.swift` hordozza a JS szemantikáját (`Number(x) || 0`, igazságérték, `Math.round`, NaN). Port sorrend (függőségi rend): workout-model ✔ → katalógus + exercises/bar/rep-range/pyramid/backoff/dumbbells ✔ → history.js logikai része ✔ → progression.js ✔ (60 szimulált emelő × 30 edzés is egyezik) → session-start/merge, supersetFlow, plates, finish-workout, onerm ✔ → élő edzés műveletei (Live.swift, a web kezelőinek másolatán mérve) ✔ → Home és Workout képernyő ✔ (UI-teszt: egy teljes demó edzés indítástól a következő, nehezebb előírásig; szett hozzáadás/törlés, bemelegítő, beírt súly kaszkádja; kontraszt) → onerm, plates, session-start, finish-workout, supersetFlow → Workout képernyő → UI-teszt egy teljes demó edzésre.
- **M2 állapota (2026-11-24 este):** a teljes edzéslogika portolva és a JS-hez mérve (kb. 46 000 generált eset, mutációs próbákkal), Home + Workout képernyő, pihenő számláló, befejezés rekordokkal; mentés minden pipálás után (UI-teszt: az app edzés közbeni kilövése után a pipák megmaradnak); üres profilon demó adat vagy a web JSON exportjának importja. Teszt: `scripts/test.sh` (kb. 3 perc), 24 GymKit-teszt, 6 UI-teszt.
- **M3 + M4 kész (2026-11-25): szinkron.** Párosítás a web kódjával (Home → ⋯ → Connect to your server; a token a Keychainben, a kapcsolat egy fájlban a dokumentum mellett, egyik sem kerül a közös dokumentumba). A telefon nem bélyegző író: amit itt mentesz, az műveletként (`finished`) megy a műveletnaplóba (`ops.json`), a szinkron beolvassa a szerver dokumentumát, rájátssza a műveleteket, és pontosan arra a revízióra ír vissza (`baseRev`, `baseWid`); 409-nél a kapott újabb példányra játssza újra. Ami a szinkron közben itt történt (újabb mentés, futó edzés), megmarad (`Sync.settle`). Első párosításkor a csak a telefonon lévő edzésekre rákérdez (feltöltés vagy kihagyás; a telefon addigi dokumentuma mindkét esetben megmarad egy fájlban). Szinkron: induláskor, előtérbe lépéskor, percenként amíg nyitva van, mentés után, lehúzásra. Tesztek: Stub szerver (409, visszaállított szerver, megújított token, 401), és a **valódi myGym API** egy ideiglenes mappán (`scripts/it-server.sh`, a `test.sh` elindítja): GymKit-teszt a web és a telefon váltakozó írásaival, valamint két UI-teszt, ahol az app a szimulátorban párosít, edzést ment, a szerveren ellenőrizzük, és a web változtatása lehúzásra lejön. Nincs még: delta feltöltés (a teljes dokumentum megy; 2026-12-14 óta gzippel, ha a szerver `/api/config`-ja `sync.gzip`-et mond, azaz a fork szinkron-átjárója fut), háttérben futó szinkron, a „Sign out everywhere” utáni újrapárosítás UI-tesztje.
- **Képernyők (2026-11-25):** Plan (hét, rutinok, rutinszerkesztő a gyakorlatok beállításaival), Stats (12 hét, testsúly és mérés, erő-trendek), History (havonta, edzés oldala a web szettszövegével, törlés), Exercises (a sajátjaid elöl, keresés, testrész, kép és videó a szerverről, saját előzmények), Settings (pihenő, honnan induljon a tervezett edzés, szinkron, JSON mentés, build). Minden szerkesztés szinkron-műveletként megy (set, setKey, upsert, remove; a valódi API-n ellenőrizve, hogy a szerver rögzíti a törlést és bélyegzi a szerkesztést). Minden gomb legalább 44 pont: UI-teszt minden képernyőn és lapon (hit-region audit). Még nincs: mértékegység-váltás (a weben), egy mentett edzés szerkesztése (csak törlés), Measurements és Progress photos, a rutinszerkesztőben szuperszett, piramis, drop/rest-pause terv, a keresés elírás-tűrése.
- **Független audit, 18 hiba javítva (2026-11-30).** A `GymStore` a GymKitbe került, a hálózat, a Keychain és a lemez cserélhető, így a store a saját belépési pontjairól tesztelhető (`StoreSyncTests`, hamis szerver két fiókkal, visszatartható/elveszthető válaszokkal; hibázó lemez). A műveletnapló (`ops.json`) a tulajdonos fiókját is tartalmazza (egy írás); más fiókhoz párosításkor a telefon adata és naplója félrekerül (`state.before-pairing-*`, `ops.before-pairing-*`), semmi nem megy át; ugyanahhoz a fiókhoz visszapárosítva folytatódik. Az első párosítás döntésig nem ment semmit. Minden párosítás/leválasztás új „korszakot” nyit, a régi válaszokat eldobja. A PUT-nyugta ellenőrzött (`rev` szám, nagyobb a régi revíziónál). Ami nem íródott ki, a felület jelzi (`storageIssue`); olvashatatlan fájlt nem ír felül. A műveletek a saját mértékegységüket hordozzák (units.js port, 1200 paritáseset). Rutinszerkesztés csak a változott mezőket küldi. Rotáció lezárása a szerveren is. `weekStart` csak 0 vagy hétfő. Privacy manifest. Paritás rögzített időzónában (Budapest), DST-teszt. `renew-on-iphone.sh` követi az utolsó sikeres telepítést és a függő újrapróbát; `it-server.sh` csak a saját példányára ír.
- **M2 még hiányzik:** a web Workout képernyőjének többi része (szett menü: bemelegítővé/munkaszetté tétel, másolás, törlés visszavonással, kudarc jel, drop/rest-pause hozzáadása élőben, effort; szuperszett párosítás; jegyzet; edzésnézetek; egyes kérdések, pl. a mérlegelés indításkor), a forgatás következő köre befejezéskor (rotation.js refillAfter), a coach-queue (queue.js) a mai rutinokhoz, egyéni gyakorlat izom-pillanatképe befejezéskor. A pihenő csak az appban fut (értesítés, Live Activity: M6).
- **Újratervezés (2026-12-09, a tulajdonos kérése: a webes app helyett a natív appra fókuszálunk, jobb UI/UX).** A myGym `docs/dev/REDESIGN.md` szabályai (ág: `redesign`): nincs kártya, nincs díszítő szín, a számok a tartalom, szavak ikonok helyett, nincs üdvözlés, sorozat (streak), konfetti, egy út minden művelethez, három hely.
  - **Fülek: Today · Log · Plan.** A Settings a Today jobb felső „Settings” szava mögött. Az Exercises könyvtár a Plan alján és minden gyakorlat nevéről érhető el; a gyakorlatonkénti fejlődés a Logban.
  - **Today:** dátum, a szerver állapota egy szürke sorban, a mai edzés neve és a gyakorlatai a mai számaikkal, egy Start gomb (az egyetlen kiemelt szín), az utolsó edzés egy sorban, a többi rutin egy listában.
  - **Workout: napló + „az aktuális szett” panel.** Fent sima lista: gyakorlatonként egy szakasz, szettenként egy sor a számokkal (`Labels.setLabel`) és egy pipával. Lent egyetlen panel a kiválasztott (alapból a következő nyitott) szettel: nagy számok −/+-szal, egy „Done”; pihenő alatt ugyanitt a visszaszámlálás. Egy sorra koppintva az lesz az aktuális. Így a léptetők csak egyszer vannak a képernyőn, és 45–101 gyakorlatos edzésnél is rövid a lista.
  - **Befejezés:** sima összegzés (idő, szettek, volumen, rekordok), konfetti és számláló animáció nélkül.
  - **Hiányzó funkciók most:** a saját gyakorlatok képe és leírása (`customEx.media` a `/api/media/<hash>`-ről, Bearerrel, lemezre gyorsítótárazva; `desc`), a rutin gyakorlatonkénti jegyzete (`cfg.note`, pl. „Backrest #4”) az edzésben; szett törlése bármelyik sorból (húzás), bemelegítővé/munkaszetté tétel, másolás (a `History` meglévő, JS-hez mért függvényeivel); gyakorlat jegyzete edzés közben; helyi értesítés a pihenő végén, ha az app háttérben van; a képernyő ébren marad edzés közben (`keepAwake`).
  - **Később:** mentett edzés szerkesztése, Live Activity, szuperszett párosítás és drop/rest-pause élőben, mértékegység-váltás.
- **A myGym oldalon kész (dev, fc7606e8, nincs telepítve):** a „Pair the mobile app” sor már nem az `android` kapcsoló mögött van; `frontend/src/fork/native-contract.json` és a hozzá tartozó teszt (lent, 1. és 2. pont).

### Mit érdemes a myGym-ben (a szerver/web oldalon) változtatni a natív app kedvéért

A szerver ma is mindent tud, ami kell (Bearer token, ami a CSRF/ORIGIN ellenőrzést is kikerüli; `/api/me` tokenmegújítás; `baseRev`/`baseWid`; gzip). Ami segít, mind forkhoz tartozó fájlban, upstream fájl nélkül:

1. **Párosító gomb a webes Settingsben.** Most az `android` kapcsoló (`FORK_OFF`) elrejti. Egy külön `pair` kapcsoló csak a „Pair the mobile app” kártyát hozná vissza. Telepítést igényel; alternatíva a `pair.sh` (5. kérdés 1.), ami telepítés nélkül megy.
2. **Szerződésteszt a myGym-ben** (`frontend/src/fork/native-contract.test.js`): a natív app által írt mezők (workouts, exWeights, bodyweight, routines…) mintái, amelyeket a web saját olvasói (`history.js`, `progression.js`) hiba nélkül olvasnak. Egy `sync-upstream.sh` utáni upstream-változás, ami ezeket átalakítja, így a webes CI-ban bukik el, nem a telefonon.
3. **A gyakorlatkatalógus egy fájlban.** A generáló szkript (ebben a repóban) a myGym `exercises-data.js`-ét olvassa; ha a myGym kiadna egy `exercises.json`-t a buildből, a natív app frissíthetné a szerverről is. Nem sürgős.

Nem kell: delta- vagy műveletvégpont a szerveren (a 409 utáni újrajátszás az appban egyszerűbb), Web Push (helyi értesítés és Live Activity helyettesíti).

## 0. A lényeg egy bekezdésben

A szerverhez nem kell nyúlni, minden megvan, ami egy natív klienshez kell:

- párosítás: `POST /api/pair/redeem` → Bearer token;
- a token megújítása: a `GET /api/me` megújítja, ha már túl van az élettartama felén;
- adatok: `GET /api/data`, `GET /api/data/rev` és a feltételes `PUT /api/data` (`baseRev`/`baseWid`, 409-es válaszban a friss dokumentummal);
- tömörítés: a gateway elfogadja a gzipet.

A web oldali `sync-merge.js` (1140 sor) **átírását javaslom kihagyni**. Helyette a natív app olyan író, amely nem bélyegez: nem küld `stamped: true`-t, ezért a szerver maga bélyegzi a változtatásait (`sync-stamps.js`, 2. pont), de csak akkor, ha a PUT arra a revízióra ment, amit az app olvasott. Ezért ütközéskor (409) az app nem összefésül, hanem **a saját műveletnaplóját játssza újra** a frissen kapott dokumentumon, és újra küldi. A dokumentum nyers JSON-ként él az appban, típusos elérőkkel, így az ismeretlen mezők érintetlenül mennek oda-vissza. A mySleep is így tartja a nyers JSON-t (`NATIVE_PLAN.md`).

A mySleep tanulsága: a logika **az első naptól Swiftben** legyen. A JS közben csak orákulum: a parity-tesztek a JS kimenetével vetik össze a Swiftet. Az iOS build Node-ot nem igényel.

## 1. Mit használ a tulajdonos, és mi marad ki a v1-ből

**Mire alapozom.**
- A fork kikapcsolt részei (`vite.config.js` `FORK_OFF`): `coach`, `checkin`, `android`, `guest`, `analysis`.
- A rejtett gyakorlatkategóriák: mobility, stretching, yoga, pilates, combat, rehab.
- A fork 101 saját commitja képernyőnként. Ezek leggyakrabban a Home-ot (12), a Settingst (8), a Workoutot, a Statsot (5–5), a Plant és a Libraryt (4–4) érintik.

A valódi adatait nem néztem meg (lásd a 2. kérdést).

| Képernyő / logika | Sor (web) | v1 |
|---|---|---|
| Workout.jsx + RestTimer, WorkoutSettingsSheet, HomeWorkout | 2162 + 142 + 89 + 101 | **igen**, egyetlen lista elrendezéssel (a „cards / list / compact” helyett) |
| Home.jsx (a következő edzés, hét/queue/rotation) + home-stats.js | 303 + 128 | **igen** |
| Plan.jsx | 472 | **igen**, olvasásra; a rotáció és a queue csak megjelenik |
| RoutineEdit.jsx | 602 | **v2**, addig a webes szerkesztő marad |
| History.jsx + history.js | 60 + 1261 | **igen** (a `history.js`-ből csak az, amit a progresszió és a lista olvas) |
| Stats.jsx | 774 | **részben**: 1RM és testsúly görbe, hőtérkép; az elemzés eleve ki van kapcsolva |
| Library.jsx + exercises.js + Media.jsx | 125 + 608 + 143 | **igen**: keresés és részletek, kép és videó |
| Settings.jsx | 1504 | **kicsi**: mértékegység, pihenőidő, párosítás és leválasztás, build szám |
| Measurements.jsx, ProgressPhotos.jsx | 237, 222 | **v2** |
| Admin.jsx, Login.jsx, MobileOnboarding.jsx | 343, 130, 144 | **nem**: a párosítás helyettesíti őket |
| progression.js | 819 | **igen, teljesen** (mind a 6 policy, a deload és a stall) |
| onerm.js, finish-workout.js, workout-model.js, supersetFlow.js | 222, 129, 402, 136 | **igen** |
| plates.js, units.js, rotation.js, queue.js, session-start.js, routines.js | 267, 110, 231, 203, 126, 233 | **igen**, abból, amit a fenti képernyők használnak |
| sync-merge.js | 1140 | **nem** (helyette a műveletnapló újrajátszása, lásd 0.) |
| recovery*.js, structuralBalance*, coach-*, check-in, import (Hevy/CSV), FIT export, zip backup, plan-share/QR, equipment profiles, gym pass, health-connect, i18n, témák | – | **nem** |

A katalógus 5632 gyakorlat (1,17 MB JSON), a rejtett kategóriák nélkül kb. 4100. Az app egy generált JSON-fájlt kap belőle a repóban, a képek és videók a szerverről jönnek. A web Workout tesztjei (`Workout.test.jsx` 3449 sor) jó forrásai a natív UI-tesztek eseteinek.

## 2. Mérföldkövek, mindegyiknél egy „kész” teszttel

A szabályok a firka-ios `CLAUDE.md`-jéből:
- teszt előre;
- `scripts/test.sh`, `FAST=1`;
- Stub `URLProtocol`;
- szerializált `Global` suite;
- `MYGYM_DEMO=1`;
- kontrasztaudit világos és sötét módban.

**Parity-tesztek.** A JS-ből előre legenerált fájlokkal (golden) dolgoznak:
- a generáló szkript a myGym checkoutot olvassa (`MYGYM_REPO`), és generált profilokon fut: a `demoSeed.js` `buildDemoState` és egy 1 éves meg egy 3 éves szintetikus profil, mint a `SYNC_SPEED.md` mérésében;
- a goldenek bekerülnek a repóba, a Node csak az újrageneráláshoz kell;
- a tulajdonos valódi adatai nem kerülnek beléjük.

| # | Mérföldkő | Kész, ha | Becslés |
|---|---|---|---|
| M0 | Váz: repó, `Config/Local.xcconfig`, `GymKit` csomag, `scripts/test.sh`, a megújító ütemezés a 3. appra, demó mód, egy UI-teszt, ami minden fület megnyit, kontrasztaudit | a `test.sh` zöld, és az app települ a telefonra a renew szkripttel | 0,5 nap |
| M1 | Az állapotdokumentum: nyers JSON érték típusos elérőkkel (workouts, routines, exWeights, bodyweight, unit, restSec…), mentés az App Group fájlba | a generált profilok beolvasva és változatlanul kiírva szemantikusan egyenlők (az ismeretlen mezők is); a Bool és a szám nem keveredik; az ezredmásodperces időbélyegek pontosak maradnak | 1 nap |
| M2 | **Edzés naplózása offline** (a legkisebb hasznos lépés): rutin indítása a Home-ról, szettek (súly, ismétlés, bemelegítő, failure, drop/rest-pause, oldalanként), szuperszett, pihenő számláló az appban, befejezés → `buildCompletedWorkout`, a következő súly a progresszióból | parity a `progression.js`, `onerm.js`, `finish-workout.js`, `workout-model.js` és `supersetFlow.js` kimenetével a generált profilokon; UI-teszt: egy demó edzés végig, és utána a Home a következő súlyt mutatja | 5 nap |
| M3 | Párosítás és letöltés: szerver címe és kód, `/api/me` megújítás, `GET /api/data`, `rev` ellenőrzés előtérbe lépéskor | Stub tesztek (401 → újrapárosítás, megújított token mentése a keychainbe); a **helyben futó valódi API**-val (`api/fork/sync-gateway.js` és `server.js`, ideiglenes `DATA_DIR`, kód a `dev-session.mjs` sütijével kért `/api/pair/create`-ből) a szimulátor a web rutinjait mutatja | 1 nap |
| M4 | **Szinkron mindkét irányba**: műveletnapló, `PUT` `baseRev`/`baseWid`-del, 409 → újrajátszás az új dokumentumon, gzip, offline sor | integrációs teszt a helyi API ellen, felváltva egy „web-íróval”: (a) offline edzés a telefonon, közben rutinszerkesztés a weben → mindkettő megmarad; (b) a web ismeretlen mezői a natív PUT után bájtra egyeznek; (c) törlés a weben nem tér vissza; (d) a szerver visszaállítása régebbi mentésből (`_wid` ág) → a telefon újraküldi a saját változtatásait | 3 nap |
| M5 | A többi képernyő: Plan (olvasás), History, Stats (1RM, testsúly, hőtérkép), Library (keresés, részletek, kép és videó gyorsítótárral), Settings | UI-teszt képernyőnként a demó módban; kontrasztaudit; a következő súly és az 1RM számai parity-vel egyeznek | 5 nap |
| M6 | Pihenő számláló a zárolt képernyőn (Live Activity), helyi értesítés a végén, a képernyő ébren tartása | a `ContentState` logikájára unit tesztek (a firka `ColorTests` mintájára világosban és sötétben is); szimulátorban a zárolt képernyő minden állapota DEBUG kapcsolóval | 1,5 nap |
| M7 | Átállás: egy hét valódi edzés a natív appal, mögötte a web | nincs adatvesztés, és a web a natív edzéseket mutatja; ezután a parity-tesztek törölhetők, a goldenek tesztfixtúrának maradnak | 1 hét használat |

Összesen kb. **17 munkanap** fejlesztés plus egy hét próbahasználat. Viszonyításul: a firka-ios kb. 4200 sor Swift, 3 nap alatt (11.22–24.); a mySleep natív része kb. 6200 sor, 4 hét alatt (10.29–11.24).

**Amit csak az iPhone tud igazolni:**
- a Live Activity és a pihenő végi értesítés lezárt telefonon, a hang és a rezgés néma módban;
- a Tailscale-en át elért `:8081` cím (MagicDNS, tanúsítvány) a telefonról, és a szinkron mobilnetről;
- a sebesség A13-on egy 3 éves profillal;
- a 7 napos megújítás három sajátfejlesztésű appal;
- a gépelés és a görgetés edzés közben, izzadt kézzel.

## 3. A legnagyobb kockázatok

1. **Az állapotdokumentum kompatibilitása** (a legnagyobb). A `useStore.js` 2003 sor, és kb. 70 kulcsa van a felső szinten. Ha a natív app egy mezőt csendben eldob vagy átalakít, az a weben is elveszik.
   - Védelem: nyers JSON-továbbítás, és kizárólag a műveletnaplón át írunk.
   - A szerver véd a nem bélyegző írók ellen (`keepUnknown`, a `deleted` és az `edited` nem zsugorodik).
   - Az M4 integrációs tesztje a valódi `server.js` ellen fut, nem stub ellen.
   - Az `active` (a folyamatban lévő edzés) a szerveren eleve csak az eszközön él, így a natív app a sajátját tarthatja.
2. **A progressziós motor** (819 sor, 6 policy, deload, stall, oldalanként, idő alapú). Két hibáját eddig csak teszt fogta meg (CONTRIBUTING). Védelem: a JS tesztjeinek átírása, majd parity generált edzéssorozatokon, policy-nként és határesetenként, plusz a firka mutációs próbája.
3. **A gyakorlatkönyvtár és a médiafájlok.** 5632 gyakorlat, kép (`exercise-media/still/<id>.webp`) és videó (`clip/<id>.mp4`) a szerverről. Az nginx 30 napos cache-fejlécet ad, de az edzőteremben nincs mindig hálózat. Védelem: a rutinokban szereplő gyakorlatok képeit az app előre letölti, a videókat igény szerint; a katalógus JSON a repóban van, frissítése egy szkript.
4. **A pihenő számláló és a Live Activity.** A web Web Pusht használ (`/api/push/rest-timer`), ez natívan APNs nélkül nem megy. Helyette helyi értesítés és Live Activity `Text(timerInterval:)`-lel. A firka-ios tanulságai érvényesek:
   - csak előtérből indítható;
   - a lezárt képernyő sötét módot ad;
   - az elavulási dátumot (stale) be kell állítani.

   Néma módban a hangot nem lehet kikényszeríteni: critical alerthez jogosultság kell, ez nem elérhető.
5. **A Workout képernyő mérete.** A web 2162 sor gesztusokkal és háromféle elrendezéssel. Védelem: egy elrendezés, natív listagesztusok, a ritka szetttípusok a 2. kérdés válasza szerint.

## 4. Hol legyen: külön repó, `~/Projects/myGym-ios` (egyetértek)

- A myGym szabálya, hogy upstream fájl nem változhat. A `frontend/ios` már foglalt (a Capacitor héj), egy második `ios/` mappa összekeverhető vele.
- A myGym ágrendje (`dev` → `custom` csak a tulajdonos szavára, utána szerverfrissítés) szerverkiadásra való. Egy iPhone-ra telepített app ezt nem igényli.
- A mySleep azért tartja az `ios/` mappát a saját repójában, mert ott a szerver a sajátja és vele együtt változik. Itt a szerver upstream, és változatlan marad.
- A firka-ios mintája másolható 1:1: `Config/Local.xcconfig`, `scripts/renew-on-iphone.sh`, `scripts/test.sh`.
- A goldenek generálója a myGym checkoutot csak olvassa (`MYGYM_REPO=~/Projects/myGym`).
- A megújító ütemezés (launchd) a harmadik appot külön bejegyzésként kapja.

## 5. Nyitott kérdések, javasolt válasszal

1. **Honnan legyen párosító kód?** A fork webes buildjében az `android` kapcsoló ki van kapcsolva. Ezért a Settings → „Pair the mobile app” gomb nem látszik, pedig a `/api/pair/create` útvonal él.
   - *Javaslat:* egy forkhoz tartozó szkript a Macen (`myGym-ios/scripts/pair.sh`), ami a mySleep `scripts/pair.sh`-jához hasonló:
     - Tailscale SSH-n a szerveren a `dev-session.mjs`-sel kér egy munkamenetet, és azzal hívja a `/api/pair/create`-et;
     - a kódot az appban kell beírni, vagy `mygym://pair?server=…&code=…` linkként nyílik meg.
   - Így nem kell webes változtatás és telepítés. Ellenőrizni kell, hogy a `dev-session.mjs` benne van-e az api image-ben; ha nincs, a szkript `node -e`-vel ugyanazt a `secret`-et használja.
   - *Alternatíva:* az `android` kapcsolót kettéválasztani, hogy csak a párosítás gombja jelenjen meg. Ehhez telepítés kell, és arról a tulajdonos dönt.
2. **Melyik progressziós policyt és melyik szetttípust (szuperszett, drop, rest-pause, oldalanként, idő, kardió) használod valójában?**
   - *Javaslat:* a progresszió mind a 6 policyval kerüljön be, mert közös az interfészük, és egy kihagyott policy azt jelentené, hogy egy rutin csendben nem lép tovább.
   - A szetttípusoknál a v1 azt tudja, ami a rutinjaidban szerepel. Ehhez az engedélyeddel egy exportált mentésből csak megszámolnám, melyik típus fordul elő; adatot nem másolok át, és semmi nem kerül gitbe.
3. **A rutinok szerkesztése kell-e a v1-be?**
   - *Javaslat:* nem. A v1-ben az edzés közbeni súly- és ismétlésmódosítás benne van, a rutinszerkesztő (602 sor a weben) a v2-be kerül. Addig a web a szerkesztő, ez egyben a „web és natív együtt él” helyzet próbája is.
4. **A web napi használatban marad-e az átállás után?**
   - *Javaslat:* az M7 alatt igen, tartaléknak. Utána a web a szerkesztő és a mentés marad, edzeni a natív appal fogsz.
5. **Apple Health-be írja-e az edzéseket?**
   - *Javaslat:* a v1-ben nem. Később lehet, de előbb ellenőrizni kell, hogy ingyenes fiókkal elérhető-e a képesség.
6. **Tömörítés és delta (`PUT /api/data/delta`)?**
   - *Javaslat:* a v1-ben gzipelt teljes PUT. A delta csak akkor kerüljön be, ha egy 3 éves profillal mobilneten mérhetően lassú.
