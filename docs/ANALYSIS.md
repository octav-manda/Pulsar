# PULSAR / IRIS — analiza APK-ului v5 și portul iOS

*(English summary at the end.)*

## Ce face aplicația (PULSAR-v5.apk, `ro.upb.pulsar`)

Verifică dacă în fața telefonului e un om viu, comparând **aceeași inimă** în două locuri:

| Sursă | Cum |
|---|---|
| Față | camera frontală, ML Kit găsește fața la fiecare al 3-lea cadru; media RGB pe frunte + 2 obraji → **POS** (Wang 2017) |
| Al doilea semnal, mod DEGET | camera principală din spate + blițul aprins, media zonei centrale (roșu/verde) |
| Al doilea semnal, mod PIEPT | microfonul (anvelopa sunetelor inimii, 25–140 Hz) + accelerometrul (seismocardiografie, 4–40 Hz) |

Flux: consimțământ → poziționare (fața văzută + puls bun în deget timp de 2,5 s; la 2 s se blochează expunerea/balansul de alb) → **24 s de măsurare** (se analizează 1…24 s) cu provocări aleatorii: **2× bliț stins 300 ms** (sau 2 coduri sonore de 8 tonuri 4–7,4 kHz în mod piept) și **2× flash colorat pe ecran** (magenta/cyan/galben, 400 ms) → analiză → token HMAC „sunt om” valabil 2 min.

Decizia (`PulseAnalyzer.analyze`) = toate verificările blocante trec: față ≥ 85 % din cadre, deget ≥ 85 % din timp, SNR față ≥ −3 dB, SNR deget ≥ 2 dB, |ritm față − ritm deget| ≤ 6 bpm, corelație undă ≥ 0,35 cu decalaj în [−100, +300] ms, consistență pe segmente de 8 s (ρ median ≥ 0,25, variația decalajului ≤ 150 ms), toate blițurile detectate, toate flash-urile detectate. Potrivirea bătaie-cu-bătaie (IBI) e doar bonus.

Algoritmul e corect și bine gândit (filtfilt Butterworth, POS identic cu rPPG-Toolbox, mascarea artefactelor provocărilor, segmente). Problemele sunt mai ales de **calibrare care respinge oameni reali**.

## Bug-uri găsite (Android v5)

Locațiile sunt din codul decompilat (jadx). Am verificat în bytecode tot ce părea suspect; de exemplu calculul SNR **e corect**, chiar dacă jadx îl afișa greșit.

### Respingeri false ale oamenilor reali (cele mai importante)

1. **Mascarea provocărilor distruge spectrul.** `PulseAnalyzer.analyze` → `maskInterval`: blițul stins e înlocuit cu o linie dreaptă pe 1,6 s (de 2 ori), flash-ul pe 1,3 s. Pe un semnal perfect, SNR-ul scade de la ~35 dB la ~6 dB doar din asta.
   *Fix iOS:* golurile se umplu cu continuarea periodică a pulsului (crossfade între semnalul de acum o perioadă și cel de peste o perioadă), iar masca blițului ține exact până își revine degetul (max 1,5 s). Rezultat: SNR mediu de la 6 la 30 dB pe semnal curat.
2. **Poarta SNR a degetului penalizează variabilitatea normală a ritmului (HRV).** SNR-ul standard (±0,1 Hz în jurul vârfului) nu prinde vârful lățit de HRV. Cu un HRV obișnuit pentru un tânăr în repaus (RMSSD ≈ 30 ms), ~10–30 % dintre oameni ies sub 2 dB.
   *Fix iOS:* pentru semnalul de contact se folosește o fereastră proporțională cu ritmul, ±(0,1 + 0,06·f₀) Hz, cu prag 3 dB: zgomotul pur rămâne sub ~3 dB (p99), degetele reale au ~13 dB.
3. **Segmentele pot sări pe bătaia vecină.** Corelația pe segmente de 8 s caută în toată fereastra [−250, +450] ms, care la puls > ~85 bpm e mai lată decât o bătaie. Un segment poate alege decalajul ± o perioadă, iar „variația decalajului” pică.
   *Fix iOS:* fiecare segment caută doar în ±200 ms în jurul decalajului global.
4. **Ritmul feței ia uneori armonica sau un sub-vârf** (ex. „față 134 vs deget 68 bpm”).
   *Fix iOS:* dacă fața are un vârf de cel puțin 50 % din maximul ei la ritmul degetului, se citește acolo („vârf secundar”). Un video cu alt puls tot pică.
5. **Acoperirea presupune 30 fps fix.** `MainActivity.finishMeasuring`: `expected = (end − start) · 30`. Dacă camera dă 24–27 fps (lumină slabă, telefon încins), „Față detectată” iese sub 85 % deși fața a fost tot timpul în cadru.
   *Fix iOS:* acoperirea = cadre cu față / cadre primite efectiv.
6. **Toate flash-urile trebuie detectate.** O clipire în cele 400 ms ale unui flash = respins.
   *Fix iOS:* 3 flash-uri (4 în mod wearable), se acceptă 1 ratat.

Efect cumulat, pe semnale simulate (40 de persoane / nivel de zgomot, mod deget):

| zgomot față | oameni acceptați: v5 → iOS | impostori (altă inimă, același ritm) acceptați |
|---|---|---|
| 0,05 | 28 → 37 / 40 | 0–1 / 40 |
| 0,08 | 24 → 35 / 40 | 0 / 40 |
| 0,12 | 21 → 32 / 40 | 0–1 / 40 |
| 0,16 | 10 → 23 / 40 | 0 / 40 |

### Altele

7. `matchBeats` nu e unu-la-unu: aceeași bătaie de pe față poate fi numărată pentru două din deget, deci procentul e umflat. *Fix iOS.*
8. Corelația globală folosește |ρ| și inversează semnalul dacă ρ < 0, deci acceptă și unde inversate. Am păstrat-o pentru deget/piept (e testată de voi pe hardware). Pentru wearable folosesc polaritatea fizică: ieșirea POS e volumul de sânge **inversat**, fiindcă pulsatilitatea pielii e G > B > R și ambele proiecții ies negative.
9. Mod piept: „Semnal din piept înregistrat” numără mostrele de anvelopă, care există mereu dacă merge microfonul, deci trece întotdeauna.
10. Ecranul de rezultat scrie „Deget” și în mod piept (`MainActivity.showResult`). *Fix iOS.*
11. Cheia HMAC e în aplicație (`"PULSAR-demo-key-2080"`), deci oricine decompilează APK-ul poate genera token-uri. OK pentru demo; spuneți-o în pitch sau folosiți nonce de la server + App Attest / Play Integrity.
12. Probabil (neverificat): `DualCamera.release()` închide detectorul ML Kit și `ImageReader`-ul cât timp o detecție mai ține un `Image`. Asta poate da crash la sfârșitul măsurării.
13. Modul deget cere suport Camera2 „concurrent cameras”. Multe Android-uri nu-l au și nu există fallback.

## Notele prietenului

- **„flash-uri pe ecran”:** 3–4 flash-uri colorate aleatoare (culori fără repetare consecutivă), plasate fiecare în slotul lui, deci nu se suprapun niciodată. Pe iOS evenimentul e marcat pe ceasul gazdei, la fel ca timpii cadrelor.
- **„interval între bătăile inimii + diferența între deget și față”:** pe ecranul de rezultat apar **decalajul pe bătăi** (mediana „deget − față” pe bătăile potrivite, adică întârzierea sângelui din brief) și un **grafic cu intervalele dintre bătăi (IBI)**, față vs deget/wearable, plus ρ IBI.
- **„implementat wearable”:** mod nou **WEARABLE**: orice centură sau ceas Bluetooth LE cu serviciul standard Heart Rate (0x180D): Polar H10/H9/Verity, Garmin HRM, Wahoo, Coospo, ceasuri în „broadcast HR”. Intervalele RR (1/1024 s) devin timpi absoluți de bătaie (ancorați la notificarea cu cea mai mică latență). Din ei se construiește o undă de referință care păstrează variabilitatea bătaie cu bătaie, comparată cu fața. Apple Watch nu transmite pulsul pe BLE fără o aplicație watchOS dedicată.

## Portul iOS (`ios/`)

- `PulseCore/`: pachet Swift cu tot algoritmul, port linie cu linie plus fix-urile de mai sus, și **20 de teste** (`swift test`): ritmuri 55/72/110, om real, atacuri (poză, degetul altcuiva cu alt ritm sau cu același ritm, video care nu răspunde la flash, bliț ignorat), cod sonor în zgomot, parsare BLE, reconstrucția bătăilor, token.
- `Pulsar/`: aplicația SwiftUI (iOS 17+), în română, cu paleta Android.
  - `AVCaptureMultiCamSession`: frontală + principala din spate, 30 fps blocat, BGRA 640×480, blitz (torch), expunere și balans de alb blocate după poziționare.
  - Vision (`VNDetectFaceRectanglesRequest`) la fiecare al 3-lea cadru, aceleași 3 zone ca pe Android.
  - Mod piept: `AVAudioEngine` în modul *measurement* (fără procesare), microfonul de jos, codul programat pe ceasul audio, deci pornirea e cunoscută la eșantion, cu latențele de intrare/ieșire corectate. CoreMotion la 100 Hz.
  - Mod wearable: CoreBluetooth.
  - Ecran de rezultat cu **irisul** din brief („ANALIZĂ IRIS”): fibrele și coleretul sunt desenate din intervalele dintre bătăi, iar pupila bate reluând secvența reală de bătăi. La respingere irisul rămâne gri și nemișcat.

### Build

```sh
cd ios
xcodegen generate          # brew install xcodegen
open Pulsar.xcodeproj       # sau: xcodebuild -scheme Pulsar -destination 'generic/platform=iOS' -allowProvisioningUpdates
cd PulseCore && swift test  # testele algoritmului, pe Mac
```

În `project.yml` pune-ți `DEVELOPMENT_TEAM`-ul tău. Cu Apple ID gratuit, aplicația merge 7 zile. În Debug, argumentul `-demoResult` / `-demoReject` arată ecranul de rezultat pe date simulate (util în simulator și ca rezervă pentru demo).

### Ce NU e verificat încă (de testat pe iPhone)

- **Blitzul cu ambele camere pornite** (riscul nr. 1 din brief). Aplicația verifică la pornire și, dacă nu merge, spune clar și recomandă PIEPT/WEARABLE. Varianta „secvențial deget apoi față” nu e implementată.
- Calibrarea pragurilor pe oameni reali: pragurile noi vin din teste pe semnale simulate. Măsurătorile pe 10–15 oameni din plan rămân necesare.
- Polaritatea POS e folosită doar în modul wearable; dacă pe camere reale iese invers, modul wearable va pica sistematic, iar detaliul „ρ” va arăta valori negative.
- Wearable testat doar prin simulare (centura care trimite o dată pe secundă, cu latență BLE aleatoare).

## Runda 2: măsurare refăcută, captură robustă, UI nou (EN)

**Măsurarea pulsului (PulseCore)**
- Față: **PBV** în loc de POS. Pe date simulate, corelația cu pulsul real crește de la 0,40 la 0,72 la zgomot mare și de la ~0,27 la 0,78 cu mișcări ale capului. Se calculează separat pe 3 regiuni (frunte, obraji). Regiunile se combină astfel încât una lovită de mișcare, reflexie sau pierdere iese din calcul exact în acel moment. Fața nu e niciodată „ghidată” de deget, ca un impostor să nu poată părea corelat.
- **Bug Android/v1:** filtrul „Butterworth de ordin 4” era de fapt 2 secțiuni identice (Q 0,707). Tăia ~7 dB la 50 bpm, așa că oamenii cu puls de repaus mic (44–56 bpm) picau aproape toți. Acum Q 0,54 / 1,31.
- Ritm nou (`DSP.pulseRate`), tolerant la HRV, cu armonicele numărate ca semnal. Pragurile SNR au fost recalibrate.
- Verificare nouă, blocantă: **bătaie cu bătaie**. Bătăile de pe față și din deget/wearable sunt aliniate una-la-una la un singur decalaj. Cerințe: acoperire ≥ 60 % și împrăștiere a întârzierii pe bătaie ≤ 60 ms (50 ms wearable). Este dovada cea mai puternică de „aceeași inimă”.
- Rezultate pe 40 de persoane simulate / nivel de zgomot. Oameni acceptați:
  - mod deget: 37/35/32/23/18 → **40/40/40/38/35**
  - mod wearable: 37/35/28/15/6 → **40/40/39/37/29**
  - impostori: tot 0–1 din 40
  - cu mișcări și pierderi de regiuni: 1–3 → **17–34** din 40
  - puls mic (44–56 bpm): 17/5 → **38/36** din 40
  - Limită rămasă: două inimi foarte regulate cu exact același ritm pot trece uneori (3/40). Remediul real e o înregistrare mai lungă.

**Captura**
- Regiunile feței sunt plasate după landmark-uri Vision (sprâncene, ochi, nas, gură) și urmează înclinarea capului. Se folosesc doar pixelii de piele, cu un model care se adaptează la tenul persoanei.
- Deget: controlul expunerii și al intensității blițului țintește roșu ≈ 205, ca senzorul să nu se satureze; un roșu saturat omoară pulsul. Acoperirea completă a lentilei e verificată pe o grilă 4×4.
- Watchdog-uri pentru fps, cadre pierdute, blitz stins de încălzire și stare termică. Plus fix-uri de threading la pornire/oprire.

**UI**: în engleză, stil de raport Welltory (fundal negru, un titlu mare, grilă de valori). Pe ecran rămân doar verdictul, pulsul, întârzierea pe bătăi și ritmul bătaie-cu-bătaie. Detaliile tehnice merg doar în log (Console.app, subsystem `ro.upb.pulsar.ios`).

**Calibrare pe oameni reali:** build-ul Debug salvează fiecare scanare (doar mediile de culoare pe cadru și timpii, fără imagini sau sunet) în `Documents/sessions`. Ele pot fi rulate pe Mac:

```sh
xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer \
  --domain-identifier ro.upb.pulsar.ios --source Documents/sessions --destination ./sessions
cd ios/PulseCore && PULSAR_SESSIONS=../../sessions swift test --filter ReplayTests
```

## Runda 3: testat pe iPhone 14 Plus (date reale)

- **Blițul merge cu ambele camere pornite**, 30 fps stabil pe ambele, fără cadre pierdute. Era riscul nr. 1 din brief.
- Fixuri găsite din scanările reale:
  - **Ecranul de scanare e alb.** Luminează fața ca un ring light; ecranul negru dădea o față prea întunecată, fără puls.
  - **Controlul expunerii degetului e mai calm.** Înainte se tot reajusta și strica citirea pulsului.
  - **Se mediază toți pixelii feței**, nu din 2 în 2 sau din 3 în 3. Costul e neglijabil.
  - **Bătăile sunt alese pe o undă netezită.**
- **Praguri recalibrate pe 11 scanări reale** (o persoană) plus impostori reali construiți din ele: 154 de perechi, adică fața din scanarea A cu degetul din scanarea B, și fața cu propriul deget decalat cu ±2,7 s / ±5,3 s.
  - Toate cele 7 scanări cu ritmul feței citit corect trec.
  - Toți cei 154 de impostori sunt respinși.
  - Ce îi separă: corelația undei ρ ≥ 0,45 **și** variația decalajului ≤ 65 ms. Niciun impostor real nu le îndeplinește pe amândouă.
  - **Atenție:** pragul ρ are doar 0,07 marjă și totul vine de la o singură persoană pe un singur telefon. Mai e nevoie de 10–15 oameni.
- Testele pe date reale (au nevoie de folderul `sessions/` de pe telefon):

```sh
PULSAR_SESSIONS=../../sessions swift test -c release --filter 'CrossPairTests|ReplayTests'
```

---

## English summary

The APK (PULSAR v5) checks liveness by matching one heartbeat in two places: face rPPG (POS) from the front camera, plus either a fingertip PPG (back camera + torch) or chest heart sounds / seismocardiography (mic + accelerometer). On top of that come random torch blinks / acoustic codes and coloured screen flashes. The DSP is sound. The main bugs make it **reject real people**: straight-line masking of challenge artefacts, an SNR gate that penalises normal HRV, segment lag aliasing, the face rate locking onto a harmonic, coverage computed against an assumed 30 fps, and requiring every flash. All are fixed in the iOS port, which also adds the friend's three notes: screen flashes, IBI + face→finger beat delay, and a BLE heart-rate wearable mode. It also adds the beating iris from the brief. On simulated data, real-human acceptance rises from 24/40 to 35/40 at realistic noise, with impostor acceptance staying at ≤ 1/40. Not yet verified on hardware: torch with both cameras running, threshold calibration on real people, and the wearable mode.
